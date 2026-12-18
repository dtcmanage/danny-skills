param([ValidateRange(0,6)][int]$Shard = 0, [switch]$Serial)

. (Join-Path $PSScriptRoot '../../../scripts/lib/runtime-test-admission.ps1')
Enter-RuntimeTestSuite
. (Join-Path $PSScriptRoot 'powershell-startup.ps1')
Disable-DtPowerShellStartupProfile
. (Join-Path $PSScriptRoot 'regression-fixtures.ps1')
Remove-StaleDtRegressionFixtures -TempDirectory ([IO.Path]::GetTempPath())

foreach ($name in @('DT_JOB_ID','DT_JOB_DIR','DT_BUILD_COORDINATOR_ID')) { Remove-Item -LiteralPath ('Env:' + $name) -ErrorAction SilentlyContinue }
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:passed = 0
. (Join-Path $PSScriptRoot 'tests/test-shell.ps1')
if ($Shard -eq 0 -and -not $Serial) {
    Invoke-TestShards -Script $PSCommandPath -Count 6
    exit $LASTEXITCODE
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        [Console]::Error.WriteLine("ASSERT_FAIL: $Message")
        throw "ASSERT_FAIL: $Message"
    }
    $script:passed++
}

function Write-Utf8 {
    param([string]$Path, [string]$Content)
    $parent = Split-Path -Parent $Path
    if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

$scriptDir = Split-Path -Parent $PSCommandPath
$skillRoot = Split-Path -Parent $scriptDir
$resolvedSkillRoot = (Get-Item -LiteralPath $skillRoot).ResolveLinkTarget($true)
if ($resolvedSkillRoot) { $skillRoot = $resolvedSkillRoot.FullName }
$repoRoot = Split-Path -Parent (Split-Path -Parent $skillRoot)
. (Join-Path $repoRoot 'scripts/lib/resolve-test-python.ps1')
$testPython = (Resolve-TestPython).Path
if (-not $testPython) { throw 'Test Python unavailable' }
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("dt-build-regressions-{0}" -f ([guid]::NewGuid().ToString('N')))
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
$originalFakeCliRoot = $env:DT_ROUTER_TEST_FAKE_CLI_ROOT
$env:DT_ROUTER_TEST_FAKE_CLI_ROOT = $tempRoot
$originalCodexHome = $env:CODEX_HOME
$originalLeanBootstrap = $env:DT_BUILD_LEAN_BOOTSTRAP
$originalJobId = $env:DT_JOB_ID
$originalJobDir = $env:DT_JOB_DIR
$originalCoordinatorId = $env:DT_BUILD_COORDINATOR_ID
$originalBuildStateDir = $env:DT_BUILD_STATE_DIR
$env:DT_BUILD_STATE_DIR = Join-Path $tempRoot 'registry'
# Direct-wrapper timeout fixtures and operator commands need a standalone caller.
Remove-Item Env:DT_JOB_ID, Env:DT_JOB_DIR, Env:DT_BUILD_COORDINATOR_ID -ErrorAction SilentlyContinue
# Isolate from this machine's live Codex session usage until a test sets its own fixture home.
$env:CODEX_HOME = Join-Path $tempRoot 'empty-codex-home'
New-Item -ItemType Directory -Path $env:CODEX_HOME -Force | Out-Null
$originalClaudeCredentials = $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS
$env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS = Join-Path $tempRoot 'missing-claude-credentials.json'
$originalRouterState = $env:DT_MODEL_ROUTER_STATE
$originalAlertTransport = $env:DT_MODEL_ROUTER_ALERT_TRANSPORT
$originalHeadless = $env:DT_BUILD_HEADLESS
# These fixtures own their registries and never borrow a live session's director.
$env:DT_BUILD_HEADLESS = '1'

try {
    if ($Shard -in @(0,6)) {
        & pwsh -NoProfile -File (Join-Path $scriptDir 'tests/test-job-stalls.ps1')
        Assert-True ($LASTEXITCODE -eq 0) 'job stalls interrupt waits and escalate independently through the watcher'
        & pwsh -NoProfile -File (Join-Path $scriptDir 'tests/test-control-compatibility.ps1')
        Assert-True ($LASTEXITCODE -eq 0) 'control calls refuse unsupported input before writes, echo persisted decisions, and stale copies fail the preflight'
    }
    # Independent helper suites run once, outside the wrapper fixture shards.
    if ($Shard -in @(0,1)) {
        foreach ($helper in @('test-approval-rollover.ps1','test-authority-rollover.ps1','test-acceptance-baseline.ps1','test-acceptance-gate-fixes.ps1','test-command-extractor.ps1','test-authority-discovery.ps1','test-toolbox-path.ps1')) {
            & pwsh -NoProfile -File (Join-Path $scriptDir "tests/$helper")
            Assert-True ($LASTEXITCODE -eq 0) "acceptance regression helper $helper"
        }
    }
    if ($Shard -in @(0,5)) {
        & $testPython (Join-Path $scriptDir 'tests/test-gate-scope.py')
        Assert-True ($LASTEXITCODE -eq 0) 'verified gate scope rejects stale evidence and includes working changes'
        & pwsh -NoProfile -File (Join-Path $scriptDir 'tests/test-regression-fixtures.ps1')
        Assert-True ($LASTEXITCODE -eq 0) 'stale regression fixtures expire without removing recent failures'
        & pwsh -NoProfile -File (Join-Path $scriptDir 'tests/test-powershell-startup.ps1')
        Assert-True ($LASTEXITCODE -eq 0) 'headless children bypass the shared runtime startup profile'
        & pwsh -NoProfile -File (Join-Path $scriptDir 'tests/test-gates-briefs.ps1')
        Assert-True ($LASTEXITCODE -eq 0) 'moved paths, full failure diagnostics and worker brief regressions pass'
        & pwsh -NoProfile -File (Join-Path $scriptDir 'tests/test-authority-digest.ps1')
        Assert-True ($LASTEXITCODE -eq 0) 'authority digest preference and full authorization coverage regressions pass'
        & pwsh -NoProfile -File (Join-Path $scriptDir 'tests/test-readonly-evidence.ps1')
        Assert-True ($LASTEXITCODE -eq 0) 'read-only evidence classifies real incident reads, writes, opaque programs and CLI frames'
    }
    if ($Shard -in @(0,4)) {
    & pwsh -NoProfile -File (Join-Path $scriptDir 'tests/test-tooling-hiccups.ps1')
    Assert-True ($LASTEXITCODE -eq 0) 'detached job streams, log directory and authority writer regressions pass'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'tests/test-boundary-ledger.ps1')
    Assert-True ($LASTEXITCODE -eq 0) 'boundary ledger bootstrap regressions pass'
    if ($IsWindows) {
        $selectionJunction = Join-Path $tempRoot 'dt-build-junction'
        $junction = New-Item -ItemType Junction -Path $selectionJunction -Target $skillRoot
        try {
            Assert-True ($junction.LinkType -eq 'Junction') 'model-selection fixture uses a real directory junction'
            $junctionProbe = Join-Path $tempRoot 'junction-probe.ps1'
            Write-Utf8 $junctionProbe @'
param([string]$SkillJunction, [string]$CanonicalSkill, [string]$WorkingTree)
foreach ($name in @('DT_JOB_ID','DT_JOB_DIR','DT_BUILD_COORDINATOR_ID')) { Remove-Item -LiteralPath ('Env:'+$name) -ErrorAction SilentlyContinue }
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $SkillJunction 'scripts/model-selection.ps1')
if (-not (Get-Command Publish-DtJobModelSelection -ErrorAction SilentlyContinue)) { throw 'JUNCTION_SELECTION_NOT_LOADED' }
$redacted = Invoke-SecretRedaction -Text 'token=sk-abcdefghijklmnopqrstuvwxyz123456'
if ($redacted -match 'abcdefghijklmnopqrstuvwxyz') { throw 'JUNCTION_REDACTOR_NOT_LOADED' }
# Each job entry point runs in a clean process, so the direct selection import
# above cannot mask a broken dependency when dt-job starts through the junction.
$canonicalHash = & pwsh -NoProfile -File (Join-Path $CanonicalSkill 'scripts/dt-job.ps1') tree-hash -WorkingTree $WorkingTree
if ($LASTEXITCODE -ne 0) { throw 'CANONICAL_JOB_TREE_HASH_FAILED' }
$junctionHash = & pwsh -NoProfile -File (Join-Path $SkillJunction 'scripts/dt-job.ps1') tree-hash -WorkingTree $WorkingTree
if ($LASTEXITCODE -ne 0 -or $junctionHash -notmatch '^[0-9a-f]{40}$' -or $junctionHash -cne $canonicalHash) { throw 'JUNCTION_JOB_TREE_HASH_FAILED' }
'PASS: junction selection redactor and dt-job tree-hash'
'@
            $junctionOutput = & pwsh -NoProfile -File $junctionProbe -SkillJunction $selectionJunction -CanonicalSkill $skillRoot -WorkingTree $repoRoot
            Assert-True ($LASTEXITCODE -eq 0 -and $junctionOutput -contains 'PASS: junction selection redactor and dt-job tree-hash') 'model-selection and dt-job load through a real junction in fresh processes'
        } finally { (Get-Item -LiteralPath $selectionJunction).Delete() }
    }
    & pwsh -NoProfile -File (Join-Path $scriptDir 'tests/test-cleanup-accepted-chunk.ps1')
    Assert-True ($LASTEXITCODE -eq 0) 'accepted-chunk cleanup regressions pass'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'tests/test-review-inputs.ps1')
    Assert-True ($LASTEXITCODE -eq 0) 'review input snapshot and path identity regressions pass'
    Push-Location $tempRoot
    try { $rulebook = (Invoke-TestPwsh -Script (Join-Path $scriptDir 'read-coordinator-rulebook.ps1') -CoordinatorHost codex -Full) -join "`n" }
    finally { Pop-Location }
    Assert-True ($rulebook.Contains("<skill> = $skillRoot") -and $rulebook.Contains("<danny-skills> = $repoRoot")) "rendered resume rulebook supplies resolved roots from outside the repo; exit=$LASTEXITCODE; observed=$rulebook"
    Assert-True ($LASTEXITCODE -eq 0 -and $rulebook.Length -le 20000 -and $rulebook.Contains('20,000') -and $rulebook.Contains('read-coordinator-state.ps1')) 'entry is bounded and orders compact state before marker'
    Assert-True (-not $rulebook.Contains('6. Execute milestones') -and -not $rulebook.Contains('## Model routing') -and -not $rulebook.Contains('## Usage telemetry') -and $rulebook.Contains('grants no permission')) 'entry defers execution and retains authority boundary'
    foreach ($source in @((Join-Path $repoRoot 'references/deterministic-reference-policy.md'))) {
        $body = [IO.File]::ReadAllText($source).Replace("`r`n", "`n").Trim()
        Assert-True ($rulebook.Contains($body) -and $rulebook.IndexOf($body) -eq $rulebook.LastIndexOf($body)) "single entry renders complete $source exactly once"
    }
    $resumeText = [IO.File]::ReadAllText((Join-Path $skillRoot 'references/managed-resume.md')).Replace("`r`n", "`n")
    $authorityStart = $resumeText.IndexOf('## Authority read contract')
    $authorityEnd = $resumeText.IndexOf('## Worker authority scope')
    Assert-True ($rulebook.Contains($resumeText.Substring($authorityStart, $authorityEnd - $authorityStart).Trim())) 'entry retains complete authorization contract verbatim'
    foreach ($section in @('execution','routing','context','guardrails','adapter','worker-briefs','checkpoint','lane-health','worker-authority','roll-forward','local-work','operator-actions','fast-lane','shared','authority','propagation')) {
        $sectionText = (Invoke-TestPwsh -Script (Join-Path $scriptDir 'read-coordinator-rulebook.ps1') -Section $section -Full) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0 -and $sectionText.Length -gt 300) "on-demand section $section resolves from authoritative source"
        # Relocated rules stay complete through the scripted reader, not only on disk.
        $relocated = @{ context = 'context-discipline.md'; propagation = 'skill-propagation.md' }
        if ($relocated.ContainsKey($section)) {
            $referenceBody = [IO.File]::ReadAllText((Join-Path $skillRoot "references/$($relocated[$section])")).Replace("`r`n", "`n").Trim()
            Assert-True ($sectionText.Replace("`r`n", "`n").Contains($referenceBody) -and $rulebook.Contains("- ${section}:")) "rulebook section $section renders the complete relocated reference and the entry names its trigger"
        }
        if ($section -eq 'worker-briefs') {
            Assert-True ($sectionText.Contains('worker-attempt-prompt.ps1') -and $sectionText.Contains('invoke-claude-chunk.ps1') -and $sectionText.Contains('invoke-codex-chunk.ps1')) 'worker briefs render the authoritative shared attempt contract and both wrappers'
        }
    }
    Assert-True (-not $rulebook.Contains('## Lane health') -and -not $rulebook.Contains('## Launch watch') -and $rulebook.Contains('lane-health diagnosis')) 'lane diagnosis and launch watch are deferred'
    Assert-True ($rulebook.Contains('## Before marking bootstrap') -and -not $rulebook.Contains('## Authority roll-forward') -and -not $rulebook.Contains('## Operator recovery')) 'entry defers procedures outside bootstrap'
    # This suite deliberately leaves a failing native LASTEXITCODE after its last
    # negative case. Its contract is pwsh -File's implicit successful exit.
    & pwsh -NoProfile -File (Join-Path $scriptDir 'tests/test-build-orchestrator-rules.ps1')
    Assert-True ($LASTEXITCODE -eq 0) 'worker/coordinator instruction generation regressions pass'
    # Coordinator-added budget: all safety reads and current repo text, host overhead measured separately.
    $measureBootstrap = Join-Path $scriptDir 'measure-resume-bootstrap.py'
    $bootstrapManifest = Join-Path $scriptDir 'tests/fixtures/resume-bootstrap-budget.json'
    $measureArgs = @($measureBootstrap, '--manifest', $bootstrapManifest, '--repo-root', $repoRoot)
    $canonicalRoots = @($env:CLAUDE_CONFIG_DIR, $(if ($IsWindows) { 'D:\Claude' } else { '/home/danny/Claude' }))
    foreach ($canonicalRoot in $canonicalRoots) {
        if ($canonicalRoot -and (Test-Path -LiteralPath (Join-Path $canonicalRoot 'CLAUDE.md'))) {
            $measureArgs += @('--canonical-root', $canonicalRoot)
            break
        }
    }
    & $testPython @measureArgs *> (Join-Path $tempRoot 'resume-bootstrap-budget.json')
    Assert-True ($LASTEXITCODE -eq 0) 'measured resume bootstrap read plan stays below 20,000 added tokens'
    $budget = Get-Content -Raw (Join-Path $tempRoot 'resume-bootstrap-budget.json') | ConvertFrom-Json
    Assert-True ($budget.target_tokens -eq 20000 -and $budget.total_tokens -lt 20000 -and $budget.pass) "resume budget includes single entry and complete authorization reserve ($($budget.total_tokens))"
    Assert-True ($budget.components[0].observed_tokens -gt 0 -and $budget.components[0].observed_tokens -le $budget.components[0].tokens -and $budget.components[0].observed_chars -gt 22000) 'actual multipart state digest is measured within its reserve'
    # Actual model input size is a separate gate; a large observed marker must fail.
    foreach ($tokens in @(49999, 50000, 109770)) {
        $rollout = Join-Path $tempRoot "bootstrap-$tokens.jsonl"
        $usageRow = [ordered]@{ type = 'event_msg'; payload = [ordered]@{ type = 'token_count'; info = [ordered]@{} } }
        $markRow = [ordered]@{ type = 'event_msg'; payload = [ordered]@{ type = 'item_completed'; item = [ordered]@{ type = 'CommandExecution'; command = @('pwsh', '-Verb mark-bootstrap'); aggregated_output = ('{"baseline_tokens":' + $tokens + ',"newly_marked":true}') } } }
        Write-Utf8 $rollout (($usageRow | ConvertTo-Json -Compress -Depth 8) + "`n" + ($markRow | ConvertTo-Json -Compress -Depth 8) + "`n")
        & $testPython $measureBootstrap --transcript $rollout *> (Join-Path $tempRoot "bootstrap-check-$tokens.json")
        Assert-True ($LASTEXITCODE -eq $(if ($tokens -lt 50000) { 0 } else { 1 })) "actual resume bootstrap $tokens uses the 50,000 token gate"
    }

    & $testPython (Join-Path $scriptDir 'tests/test-resume-bootstrap.py')
    Assert-True ($LASTEXITCODE -eq 0) 'Claude and Codex observed bootstrap fixtures pass'

    # A managed resume reads existing authority without re-registering or changing the cursor.
    $savedBuildStateDir = $env:DT_BUILD_STATE_DIR
    try {
        $env:DT_BUILD_STATE_DIR = Join-Path $tempRoot 'resume-registry'
        $resumeFolder = Join-Path $tempRoot 'resume-run'
        New-Item -ItemType Directory -Path $resumeFolder -Force | Out-Null
        $resumeState = Join-Path $tempRoot '_build-state.md'
        $oldCheckpoint = "status: IN_PROGRESS`nrun_status: runnable`nlast_consumed_event_seq: 7`nBoundary: source only; no deploy.`n" + ('history ' * 1200)
        Write-Utf8 $resumeState $oldCheckpoint
        Invoke-TestPwsh -Script (Join-Path $scriptDir 'dt-job.ps1') register-run -RunFolder $resumeFolder -BuildStatePath $resumeState -RunId resume-fixture -PinnedHost codex -Managed -Json *> $null
        Assert-True ($LASTEXITCODE -eq 0) 'resume fixture registration succeeds'
        Write-Utf8 (Join-Path $resumeFolder 'coordinator.lease') '{"coordinator_id":"fixture","host":"codex","launched_by":"watcher","released_utc":null}'
        Write-Utf8 (Join-Path $resumeFolder 'approvals.json') '{"awaiting":null,"approvals":[{"operation":"source-only","approved_by":"danny"}]}'
        $recordScript = Join-Path $scriptDir 'read-resume-record.ps1'
        $record = Invoke-TestPwsh -Script $recordScript -RunFolder $resumeFolder -RunId resume-fixture -BuildStatePath $resumeState -CoordinatorId fixture
        Assert-True ($LASTEXITCODE -eq 0) 'existing managed record is readable without intake'
        $record = ($record -join "`n") | ConvertFrom-Json
        Assert-True ($record.state.last_consumed_event_seq -eq 7 -and $record.approvals.approvals[0].operation -eq 'source-only' -and (Get-Content -Raw $resumeState) -ceq $oldCheckpoint) 'resume preserves cursor/checkpoint and exposes complete approvals'
        Invoke-TestPwsh -Script $recordScript -RunFolder $resumeFolder -RunId wrong-run -BuildStatePath $resumeState -CoordinatorId fixture *> $null
        Assert-True ($LASTEXITCODE -ne 0) 'resume rejects mismatched run identity'
        Invoke-TestPwsh -Script $recordScript -RunFolder $resumeFolder -RunId resume-fixture -BuildStatePath $resumeState -CoordinatorId intruder *> $null
        Assert-True ($LASTEXITCODE -ne 0) 'resume rejects a different coordinator holder'
        $candidate = Join-Path $tempRoot 'checkpoint-candidate.md'
        Write-Utf8 $candidate "status: IN_PROGRESS`nrun_status: finished`nlast_consumed_event_seq: 0`nstatus_line: M04 is waiting for its review job to finish; next, merge M04 and start M05.`nBoundary: source only; no deploy.`nHistory: checkpoint-history/`n"
        $writer = Join-Path $scriptDir 'write-resume-checkpoint.ps1'
        $written = Invoke-TestPwsh -Script $writer -RunFolder $resumeFolder -BuildStatePath $resumeState -ContentPath $candidate
        Assert-True ($LASTEXITCODE -eq 0) 'lean checkpoint rewrite succeeds for an oversized legacy checkpoint'
        $written = ($written -join "`n") | ConvertFrom-Json
        $next = Get-Content -Raw $resumeState
        Assert-True ($next -match 'run_status: runnable' -and $next -match 'last_consumed_event_seq: 7' -and $next.Contains('source only; no deploy.') -and (Get-Content -Raw $written.history) -ceq $oldCheckpoint) 'writer archives old history and preserves the latest owned fields and candidate boundary'
        Write-Utf8 $candidate ($next + ('x' * 8192))
        Invoke-TestPwsh -Script $writer -RunFolder $resumeFolder -BuildStatePath $resumeState -ContentPath $candidate *> $null
        Assert-True ($LASTEXITCODE -ne 0 -and (Get-Content -Raw $resumeState) -ceq $next) 'oversized candidate fails without changing the checkpoint'
        # status_line: required, plain English, at most 200 characters, and outside the 8 KiB count.
        $statusCases = [ordered]@{
            missing = "run_status: runnable`nlast_consumed_event_seq: 0`nBoundary: source only.`n"
            placeholder = "run_status: runnable`nlast_consumed_event_seq: 0`nstatus_line: __STATUS_LINE__`n"
            compressed = "run_status: runnable`nlast_consumed_event_seq: 0`nstatus_line: Now M09phase2j0359;nativej0360queuedRust waiting on the merge queue today`n"
            terse = "run_status: runnable`nlast_consumed_event_seq: 0`nstatus_line: M09 running j0359`n"
            long = "run_status: runnable`nlast_consumed_event_seq: 0`nstatus_line: $((@('M09 is building the export page') * 8) -join ' and ')`n"
            twice = "run_status: runnable`nlast_consumed_event_seq: 0`nstatus_line: M09 is building the export page in job j-0359 now.`nstatus_line: M09 is building the export page in job j-0359 now.`n"
        }
        foreach ($case in $statusCases.GetEnumerator()) {
            Write-Utf8 $candidate $case.Value
            $refusal = (Invoke-TestPwsh -Script $writer -RunFolder $resumeFolder -BuildStatePath $resumeState -ContentPath $candidate 2>&1) -join ' '
            Assert-True ($LASTEXITCODE -ne 0 -and $refusal -match 'DT_CHECKPOINT_STATUS_LINE' -and (Get-Content -Raw $resumeState) -ceq $next) "a $($case.Key) status_line is refused without changing the checkpoint ($refusal)"
        }
        $plain = 'status_line: M09 is building the export page in job j-0359; the native-app patch waits for the M09 merge, about 40 minutes; next, review M09 at commit 3f9c2ab1 per design/roadmap.md.'
        $body = "run_status: runnable`nlast_consumed_event_seq: 0`n$plain`nBoundary: source only.`n"
        $body += 'x' * (8192 - [Text.Encoding]::UTF8.GetByteCount($body) + [Text.Encoding]::UTF8.GetByteCount("$plain`n"))
        Write-Utf8 $candidate $body
        Invoke-TestPwsh -Script $writer -RunFolder $resumeFolder -BuildStatePath $resumeState -ContentPath $candidate *> $null
        Assert-True ($LASTEXITCODE -eq 0 -and [Text.Encoding]::UTF8.GetByteCount((Get-Content -Raw $resumeState)) -gt 8192 -and (Get-Content -Raw $resumeState).Contains($plain)) 'a plain status_line passes and does not count toward the 8 KiB cap'
        $template = Get-Content -Raw -LiteralPath (Join-Path $skillRoot '../dt-pipeline/templates/build-state-template.md')
        Assert-True ($template -match '(?m)^status_line: __STATUS_LINE__$' -and $template.Contains('at most 200 characters') -and $template.Contains('build-decision-log.md')) 'the build-state template carries the required status_line field'
    }
    finally { $env:DT_BUILD_STATE_DIR = $savedBuildStateDir }

    # Stream logs echo bootstrap memory and are excluded, while ordinary reports remain checked.
    $downgradeDir = Join-Path $tempRoot 'downgrade-stream'
    New-Item -ItemType Directory -Path $downgradeDir -Force | Out-Null
    Write-Utf8 (Join-Path $downgradeDir 'worker.stream.log') 'for now we defer this until later'
    Write-Utf8 (Join-Path $downgradeDir 'report.md') 'All required behavior is implemented.'
    foreach ($path in @($downgradeDir, (Join-Path $downgradeDir 'worker.stream.log'))) {
        Invoke-TestPwsh -Script (Join-Path $scriptDir 'check-downgrade-language.ps1') -Path $path -Recurse -Json *> (Join-Path $tempRoot 'downgrade-stream.json')
        Assert-True ($LASTEXITCODE -eq 0) 'downgrade scan skips stream logs in directory and direct-file inputs'
    }
    Write-Utf8 (Join-Path $downgradeDir 'report.md') 'for now we defer this until later'
    Invoke-TestPwsh -Script (Join-Path $scriptDir 'check-downgrade-language.ps1') -Path $downgradeDir -Recurse -Json *> (Join-Path $tempRoot 'downgrade-report.json')
    Assert-True ($LASTEXITCODE -eq 1) 'downgrade scan still rejects ordinary report language'

    # Both orchestrator retry passages must consume diagnosis before escalation.
    $skillText = Get-Content -Raw -LiteralPath (Join-Path $skillRoot 'SKILL.md')
    $retryPassages = @(
        [regex]::Match($skillText, '(?m)^- \*\*Retry once:\*\*[^\r\n]+').Value,
        [regex]::Match($skillText, '(?s)- c\. \*\*Run the chunk through the canonical lane\.\*\*.*?(?=- c1\.)').Value
    )
    foreach ($passage in $retryPassages) {
        $text = $passage -replace '\s+', ' '
        Assert-True ($text -match 'Run the dispatch diagnosis before any `-EscalateFrom`; consume the wrapper result first\.' ) 'retry passage diagnoses before escalation'
        Assert-True ($text -match 'On `ROUTER_VENDOR_INCIDENT` re-dispatch once on the result''s `backup_pick` and print its own `MODEL_SELECTION` line; this retry consumes no attempt, as for `ROUTER_LIMIT`\.') 'incident retry uses returned backup with disclosure and no attempt charge'
        Assert-True ($text -match 'On `ROUTER_UNEXPLAINED` do not re-dispatch, escalate, or demote; stop the piece \(the wrapper already retried once and paged\)\.') 'unexplained stops without another retry or quality signal'
        Assert-True ($text -match 'On `ROUTER_OFFLINE` the piece fails as `environment`; the orchestrator''s own resume handles it\.') 'offline returns to orchestrator resume as environment'
        Assert-True ($text.IndexOf('run the dispatch diagnosis', [StringComparison]::OrdinalIgnoreCase) -lt $text.IndexOf('`-EscalateFrom')) 'diagnosis precedes first escalation reference'
        Assert-True ($text -match 'two-attempt budget' -and $text -match 'standard.*`-RetryAtHardFrom <failed model>' -and $text -match 'hard.*`-EscalateFrom <failed model>' -and $text -match 'without tiers.*`-EscalateFrom <failed model>` as before') 'both retry passages use standard-to-hard or hard-to-escalation within two attempts and keep escalation for untiered categories'
    }

    # Extract once: a backticked python -m pytest command must not produce an
    # inner duplicate pytest invocation.
    . (Join-Path $repoRoot 'scripts\extract-named-artifacts.ps1')
    $extracted = Extract-NamedArtifacts -Text 'Run `python -m pytest tests/test_one.py -q` and capture PASS/FAIL.'
    Assert-True ($extracted.commands.Count -eq 1) "python -m pytest was extracted more than once"
    Assert-True ($extracted.commands[0] -eq 'python -m pytest tests/test_one.py -q') "wrong extracted command"
    # B2 fix 11: the shared recognizer matches dt-roadmap's producer (python3, bash, ./x, uv, make, ...).
    foreach ($runnable in @('python3 gates/m01.py', 'python3.12 -m pytest -q', 'bash tests/run.sh', 'sh ./check.sh', './run-tests.sh --fast', 'uv run pytest -n 4', 'npx vitest run', 'pnpm test', 'make test', 'go test ./...', 'cargo test', 'python', 'pytest')) {
        $hit = Extract-NamedArtifacts -Text ("Run ``$runnable`` and capture PASS/FAIL.")
        Assert-True (@($hit.commands) -ccontains $runnable) "runnable command recognized: $runnable"
    }
    foreach ($prose in @('pythonic_style', 'shell-out', 'make-believe', 'gopher', 'uvicorn app:main', 'cargo-cult', 'npmrc', './', 'bashful')) {
        $miss = Extract-NamedArtifacts -Text ("See ``$prose`` here.")
        Assert-True (@($miss.commands).Count -eq 0) "prose backtick is not a command: $prose"
    }
    $shPath = Extract-NamedArtifacts -Text 'The gate script is `scripts/bulk-archive-cleanup/verify-and-destroy.sh`.'
    Assert-True (@($shPath.artifacts) -contains 'scripts/bulk-archive-cleanup/verify-and-destroy.sh') '.sh file paths are named artifacts'
    $python3Roadmap = Join-Path $tempRoot 'roadmap-python3.md'
    $python3Text = [IO.File]::ReadAllText((Join-Path $scriptDir 'tests/fixtures/intake-gate-tooling-roadmap.md')).Replace('Run `python scripts/repair_campaign_manifest.py', 'Run `python3 scripts/repair_campaign_manifest.py').Replace('Run `pwsh -NoProfile -File tests/slow.ps1` and capture PASS/FAIL. |', 'Run `bash tests/slow.sh` and capture PASS/FAIL. |')
    Assert-True ($python3Text.Contains('`python3 scripts/repair') -and $python3Text.Contains('`bash tests/slow.sh`')) 'python3 roadmap fixture was built'
    Write-Utf8 -Path $python3Roadmap -Content $python3Text
    $validatorOut = & pwsh -NoProfile -File (Join-Path $repoRoot 'skills/dt-roadmap/scripts/roadmap-validator.ps1') -RoadmapPath $python3Roadmap -SchemaPath (Join-Path $repoRoot 'skills/dt-roadmap/references/roadmap-schema.md') -Json 2>&1
    Assert-True ($LASTEXITCODE -eq 0 -and ($validatorOut -join ' ') -notmatch 'VERIFICATION_NAMES_NO_RUNNABLE') "roadmap whose only checks are python3/bash commands validates ($(($validatorOut -join ' ').Substring(0, [Math]::Min(300, ($validatorOut -join ' ').Length))))"

    # Extension matches must end at the path token. In particular, `.js` must
    # never consume the prefix of a `.json` fixture named inside a command.
    $jsonExtracted = Extract-NamedArtifacts -Text 'Run `python scripts/repair_campaign_manifest.py --fixture tests/fixtures/service_split/v1/campaign-3.json --preview`.'
    Assert-True ($jsonExtracted.artifacts -contains 'tests/fixtures/service_split/v1/campaign-3.json') "JSON fixture path was not extracted exactly"
    Assert-True (-not ($jsonExtracted.artifacts -contains 'tests/fixtures/service_split/v1/campaign-3.js')) "JSON fixture path was truncated to .js"
    $unsupportedSuffixes = @(
        @{ Path = 'tests/assets/bundle.js.map'; Prefix = 'tests/assets/bundle.js' },
        @{ Path = 'tests/assets/check.ps1-old'; Prefix = 'tests/assets/check.ps1' },
        @{ Path = 'tests/assets/receipt.json.tmp'; Prefix = 'tests/assets/receipt.json' }
    )
    foreach ($case in $unsupportedSuffixes) {
        $unsupported = Extract-NamedArtifacts -Text ("Inspect ``python scripts/check.py --input {0}``." -f $case.Path)
        Assert-True (-not ($unsupported.artifacts -contains $case.Prefix)) ("unsupported suffix was truncated to {0}" -f $case.Prefix)
    }

    # A nested-path command target (e.g. `pwsh -File skills/dt-build/scripts/...`)
    # must never be truncated to a bare `scripts/...`/`tests/...` tail. That
    # truncated tail is what the acceptance gate looks for on disk, does not
    # find, and falsely reports as a missing artifact -- blocking a milestone
    # whose named scripts are actually present.
    $truncationText = 'Run `pwsh -NoProfile -File skills/dt-build/scripts/test-x.ps1` then ' +
        '`pwsh -NoProfile -File skills/dt-review/tests/run-tests.ps1` and confirm both exit 0.'
    $truncationExtracted = Extract-NamedArtifacts -Text $truncationText
    Assert-True ($truncationExtracted.commands.Count -eq 2) "nested-path pwsh commands were not extracted exactly twice"
    Assert-True ($truncationExtracted.commands -contains 'pwsh -NoProfile -File skills/dt-build/scripts/test-x.ps1') "full command naming skills/dt-build/scripts/test-x.ps1 was not preserved"
    Assert-True ($truncationExtracted.commands -contains 'pwsh -NoProfile -File skills/dt-review/tests/run-tests.ps1') "full command naming skills/dt-review/tests/run-tests.ps1 was not preserved"
    Assert-True (-not ($truncationExtracted.artifacts -contains 'scripts/test-x.ps1')) "nested path was truncated to scripts/test-x.ps1"
    Assert-True (-not ($truncationExtracted.artifacts -contains 'tests/run-tests.ps1')) "nested path was truncated to tests/run-tests.ps1"
    Assert-True ($truncationExtracted.artifacts.Count -eq 0) "nested-path command produced an unexpected (possibly truncated) artifact"

    # The shared helper and the gate's dependency-free inline copy are one
    # contract. Compare their parsed function extents so either copy drifting
    # alone fails this regression suite.
    $helperTokens = $null
    $helperErrors = $null
    $inlineTokens = $null
    $inlineErrors = $null
    $helperAst = [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $repoRoot 'scripts\extract-named-artifacts.ps1'),
        [ref]$helperTokens,
        [ref]$helperErrors
    )
    $inlineAst = [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $scriptDir 'verify-milestone-acceptance.ps1'),
        [ref]$inlineTokens,
        [ref]$inlineErrors
    )
    Assert-True ($helperErrors.Count -eq 0 -and $inlineErrors.Count -eq 0) "artifact extractor scripts did not parse"
    $helperFunction = $helperAst.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Extract-NamedArtifacts'
    }, $true)
    $inlineFunction = $inlineAst.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Extract-NamedArtifacts'
    }, $true)
    Assert-True ($null -ne $helperFunction -and $null -ne $inlineFunction) "artifact extractor function was not found in both scripts"
    Assert-True ($helperFunction.Extent.Text -ceq $inlineFunction.Extent.Text) "shared and inline artifact extractor function bodies drifted"

    }
    # Model router state is isolated: a temp state folder, a fresh catalog-check stamp (no
    # network), and a fake alert transport (no real alert can be sent).
    $routerState = Join-Path $tempRoot 'router-state'
    New-Item -ItemType Directory -Path $routerState -Force | Out-Null
    $env:DT_MODEL_ROUTER_STATE = $routerState
    Write-Utf8 -Path (Join-Path $routerState 'last-check.json') -Content (@{ checked_at = (Get-Date).ToString('o') } | ConvertTo-Json)
    $fakeAlertTransport = Join-Path $tempRoot 'fake-alert-transport.ps1'
    Write-Utf8 -Path $fakeAlertTransport -Content @'
param($request)
if ($request['kind'] -eq 'secret') { return 'fake-secret' }
if ([string]$request['uri'] -like '*/oauth2/applications/@me') { return [pscustomobject]@{ owner = [pscustomobject]@{ id = '1' } } }
return [pscustomobject]@{ id = 'fake' }
'@
    $env:DT_MODEL_ROUTER_ALERT_TRANSPORT = $fakeAlertTransport
    # Approved fixture roster matches the shipped default; all router assertions use it.
    . (Join-Path $repoRoot 'scripts\resolve-codex-model.ps1')
    $cachePath = Join-Path $tempRoot 'models.json'
    Write-Utf8 -Path $cachePath -Content @'
{"models":[
  {"slug":"gpt-6-astra","visibility":"list","priority":1,"upgrade":null,"description":"Frontier intelligence for the most demanding work."},
  {"slug":"gpt-6-sol","visibility":"list","priority":2,"upgrade":null,"description":"Workhorse model for coding and everyday work."},
  {"slug":"gpt-6-luna","visibility":"list","priority":3,"upgrade":null,"description":"Fast and affordable model for easier tasks."},
  {"slug":"gpt-5.6-sol","visibility":"list","priority":4,"upgrade":null},
  {"slug":"gpt-5.6-terra","visibility":"list","priority":7,"upgrade":null},
  {"slug":"gpt-5.6-luna","visibility":"list","priority":8,"upgrade":null},
  {"slug":"gpt-6-codex-spark","visibility":"list","priority":0,"upgrade":null},
  {"slug":"gpt-reserve","visibility":"hide","priority":3,"upgrade":null}
]}
'@
    # The roster's coder is GPT-6.1 Sol. The catalog
    # above stays 6.0-only for the legacy generation-ladder check below, which only looks at the newest generation.
    $routerCachePath = Join-Path $tempRoot 'models-router.json'
    Write-Utf8 -Path $routerCachePath -Content ((Get-Content -Raw -LiteralPath $cachePath).Replace('{"models":[', '{"models":[' + "`n" + '  {"slug":"gpt-6.1-sol","visibility":"list","priority":2,"upgrade":null,"description":"Workhorse model for coding and everyday work."},'))
    . (Join-Path $repoRoot 'scripts\model-router\resolve-model.ps1')
    $fixtureRoster = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'references/model-router/default-roster.json') | ConvertFrom-Json -Depth 20
    $fixtureRoster.approved = $true; $fixtureRoster.approved_at = '2026-10-01T00:00:00Z'
    Write-Utf8 -Path (Join-Path $routerState 'roster.json') -Content ($fixtureRoster | ConvertTo-Json -Depth 20)
    $routerCatalog = Get-Content -Raw -LiteralPath $routerCachePath | ConvertFrom-Json -Depth 20
    foreach ($case in @(@('complex-coding',$true,'medium'),@('routine-coding',$false,'medium'),@('mechanical',$false,'low'),@('code-review',$false,'medium'))) {
        foreach ($lane in @('codex','claude')) {
            $pick = Resolve-RouterModel -Category $case[0] -Lane $lane -Protected:$case[1] -Catalog $routerCatalog -SkipModelCheck
            $job = $fixtureRoster.jobs.(Get-RouterCategoryJob -Category $case[0])
            $want = if ($job.first_vendor -eq $lane) { $job.first } else { $job.backup }
            Assert-True ($pick.model -eq $want -and $pick.effort -eq $case[2] -and $pick.roster_source -eq 'state') "roster pick and effort $($case[0])/$lane"
        }
    }
    $emptyState = Join-Path $tempRoot 'empty-router-state'; New-Item -ItemType Directory -Path $emptyState | Out-Null
    $env:DT_MODEL_ROUTER_STATE = $emptyState
    try {
        $pick = Resolve-RouterModel -Category routine-coding -Lane claude -Catalog $routerCatalog -SkipModelCheck
        Assert-True ($pick.model -eq 'claude-opus-5-5' -and $pick.effort -eq 'medium' -and $pick.roster_source -eq 'default') 'default roster fallback and effort'
    } finally { $env:DT_MODEL_ROUTER_STATE = $routerState }
    Assert-True ((@(Get-CodexModelLadder -Catalog (Get-Content -Raw -LiteralPath $cachePath | ConvertFrom-Json)) -join ',') -eq 'gpt-6-sol,gpt-6-luna') "frontier model leaked into the automatic ladder"
    Assert-True ((Resolve-CodexModel -Tier complex -PreferredModel 'gpt-6-astra' -CachePath $cachePath -Strict 3>$null) -eq 'gpt-6-astra') "explicit frontier override was not honored"
    $retiringCache = Join-Path $tempRoot 'models-retiring.json'
    Write-Utf8 -Path $retiringCache -Content '{"models":[{"slug":"gpt-6.1-sol","visibility":"list","priority":1,"upgrade":{"model":"gpt-6-luna"}},{"slug":"gpt-6-luna","visibility":"list","priority":2,"upgrade":null}]}'
    $retiringRejected = $false
    try { [void](Resolve-CodexModel -Tier complex -CachePath $retiringCache -Strict) } catch { $retiringRejected = $_.Exception.Message -match 'unselectable' }
    Assert-True $retiringRejected "roster resolver accepted a retiring model on a constrained lane"
    $overrideRejected = $false
    try { [void](Resolve-CodexModel -Tier standard -PreferredModel 'gone-model' -CachePath $cachePath -Strict) }
    catch { $overrideRejected = $true }
    Assert-True $overrideRejected "strict resolver silently replaced an unselectable override"
    $effortCache = Join-Path $tempRoot 'models-effort.json'
    Write-Utf8 -Path $effortCache -Content '{"models":[{"slug":"gpt-6.1-sol","visibility":"list","priority":1,"supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"},{"effort":"xhigh"}]}]}'
    $fallbackModel = Resolve-CodexModel -Tier standard -CachePath $effortCache -Strict
    $effortRejected = $false
    try { [void](Assert-CodexReasoningEffort -Model $fallbackModel -Effort max -CachePath $effortCache -Strict) }
    catch { $effortRejected = $true }
    Assert-True $effortRejected "unsupported reasoning effort was not rejected after model fallback"

    $workingTree = Join-Path $tempRoot 'working-tree'
    New-Item -ItemType Directory -Path (Join-Path $workingTree 'tests') -Force | Out-Null
    Write-Utf8 -Path (Join-Path $workingTree 'tests\noisy.ps1') -Content @'
1..3000 | ForEach-Object {
    Write-Output ("stdout-{0:D5}-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" -f $_)
    [Console]::Error.WriteLine(("stderr-{0:D5}-yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy" -f $_))
}
'@
    Write-Utf8 -Path (Join-Path $workingTree 'tests\slow.ps1') -Content 'Start-Sleep -Seconds 5'
    Write-Utf8 -Path (Join-Path $workingTree 'scripts\repair_campaign_manifest.py') -Content 'raise SystemExit(0)'
    Write-Utf8 -Path (Join-Path $workingTree 'tests\fixtures\service_split\v1\campaign-3.json') -Content '{"synthetic":true}'
    & git -C $workingTree init -q
    & git -C $workingTree config user.email 'fixture@example.invalid'
    & git -C $workingTree config user.name 'Fixture'
    & git -C $workingTree add .
    & git -C $workingTree commit -q -m 'working tree fixture'
    $workingSha = (& git -C $workingTree rev-parse HEAD).Trim()

    $roadmap = Join-Path $tempRoot 'roadmap.md'
    Write-Utf8 -Path $roadmap -Content @'
---
schema_version: 1
source_artifact: fixture
generated_at_utc: 2026-07-12T00:00:00Z
---

## Milestones
| id | name | dependencies | chunks | verification-mode | baseline-floor | acceptance-checks | decision-basis |
| :-- | :-- | :-- | :-- | :-- | :-- | :-- | :-- |
| M01 | Foundation | - | chunk-m01 | machine-checkable | none | Run `pwsh -NoProfile -File tests/noisy.ps1` and capture PASS/FAIL. | fixture |
| M02 | Cut over with rollback intact | M01 | chunk-m02 | machine-checkable | M01 | Run `pwsh -NoProfile -File tests/slow.ps1` and capture PASS/FAIL. | fixture |
| M03 | JSON artifact extraction | M02 | chunk-m03 | machine-checkable | M02 | Run `python scripts/repair_campaign_manifest.py --fixture tests/fixtures/service_split/v1/campaign-3.json --preview` and capture PASS/FAIL. | fixture |

## Chunks
| chunk-slug | milestone-id | model-routing | reference-pack-entitlement |
| :-- | :-- | :-- | :-- |
| chunk-m01 | M01 | codex | contracts, glossary |
| chunk-m02 | M02 | codex | contracts, glossary |
| chunk-m03 | M03 | codex | contracts, glossary |

## Verification Manifest
| check-id | milestone-id | execution-scope | prerequisites | mode | procedure |
| :-- | :-- | :-- | :-- | :-- | :-- |
| chk-m01-first | M01 | integration | none | machine-checkable | Run an end-to-end check with `pwsh -NoProfile -File tests/noisy.ps1`. |
| chk-m01 | M01 | integration | none | machine-checkable | Run `pwsh -NoProfile -File tests/noisy.ps1` and capture PASS/FAIL. |
| chk-m02 | M02 | integration | M01 | machine-checkable | Run `pwsh -NoProfile -File tests/slow.ps1` and capture PASS/FAIL. |
| chk-m03 | M03 | integration | M02 | machine-checkable | Run `python scripts/repair_campaign_manifest.py --fixture tests/fixtures/service_split/v1/campaign-3.json --preview` and capture PASS/FAIL. |

## Dependency Graph (Mermaid)
```mermaid
graph TD
  M01 --> M02
  M02 --> M03
```

## Sequential Gantt (Mermaid)
```mermaid
gantt
  title Fixture
  dateFormat X
  section Build
  M01 :m01, 0, 1
  M02 :m02, after m01, 1
```
'@

    # Intake validates real design coverage, including in synthetic roadmaps.
    $fixtureDesign = Join-Path $tempRoot 'fixture-design.md'
    Write-Utf8 -Path $fixtureDesign -Content "# Fixture`n## Requirements`n- Foundation.`n- Cutover.`n- JSON extraction.`n"
    $coveredRoadmap = (Get-Content -Raw -LiteralPath $roadmap).Replace('source_artifact: fixture', "source_artifact: $fixtureDesign")
    $coveredRoadmap += @"

## Design Coverage
| requirement-id | requirement | build-id | milestone-id | owner | reason |
| --- | --- | --- | --- | --- | --- |
| L3 | Foundation. | main | M01 | - | - |
| L4 | Cutover. | main | M02 | - | - |
| L5 | JSON extraction. | main | M03 | - | - |
## Coverage Builds
| build-id | input-path |
| --- | --- |
| main | $fixtureDesign |
"@
    Write-Utf8 -Path $roadmap -Content $coveredRoadmap

    if ($Shard -in @(0,6)) {
    # Multi-check load-bearing evidence must include the first check rather than
    # only the last row, and common production/cutover wording must classify.
    $loadJson = & pwsh -NoProfile -File (Join-Path $scriptDir 'identify-load-bearing.ps1') -RoadmapPath $roadmap -Json
    $load = $loadJson | ConvertFrom-Json
    Assert-True ($load.load_bearing_milestones -contains 'M01') "first of multiple verification rows was missed"
    Assert-True ($load.load_bearing_milestones -contains 'M02') "cutover milestone was missed"

    # High-volume stdout+stderr must complete without pipe deadlock and execute
    # the named command exactly once.
    . (Join-Path $repoRoot 'scripts/model-router/dispatch-evidence.ps1')
    $acceptanceContext = New-RouterDispatchContext -Project $workingTree -Category routine-coding -LogicalTaskId 'acceptance-fixture'
    $dispatchProv = Join-Path $tempRoot 'acceptance-fixture.provenance.json'
    Write-RouterDispatchEvidence $dispatchProv ([pscustomobject]@{start_commit=$workingSha}) $acceptanceContext -ExitCode 0
    $verifyJson = & pwsh -NoProfile -File (Join-Path $scriptDir 'verify-milestone-acceptance.ps1') `
        -RoadmapPath $roadmap -MilestoneId M01 -WorkingTree $workingTree -RunTests -CommandTimeoutMs 30000 -DispatchId $acceptanceContext.dispatch_id -ProvenancePath $dispatchProv -Json
    Assert-True ($LASTEXITCODE -eq 0) "high-volume verifier failed"
    $verify = $verifyJson | ConvertFrom-Json
    Assert-True ($verify.status -eq 'PASS') "high-volume verifier did not PASS"
    Assert-True ($verify.commands_named.Count -eq 1) "verifier ran a duplicate command"
    Assert-True (-not $verify.command_results[0].timed_out) "high-volume verifier timed out"
    $verifiedDispatch = Get-Content -Raw $dispatchProv | ConvertFrom-Json
    Assert-True ($verify.dispatch_id -ceq $acceptanceContext.dispatch_id -and $verifiedDispatch.independent_acceptance -eq $true) 'independent verifier joins acceptance by dispatch identity'

    # The gate's inline extractor must preserve a JSON fixture path exactly; a
    # shared-helper-only assertion would not prevent the synchronized copy from
    # drifting back to the `.js` prefix bug.
    $jsonGateRaw = & pwsh -NoProfile -File (Join-Path $scriptDir 'verify-milestone-acceptance.ps1') `
        -RoadmapPath $roadmap -MilestoneId M03 -WorkingTree $workingTree -Json
    Assert-True ($LASTEXITCODE -eq 0) "JSON artifact inspection failed"
    $jsonGate = $jsonGateRaw | ConvertFrom-Json
    Assert-True ($jsonGate.status -eq 'INSPECT_ONLY') "JSON artifact inspection returned the wrong status"
    Assert-True ($jsonGate.artifacts_named -contains 'tests/fixtures/service_split/v1/campaign-3.json') "gate did not preserve the JSON fixture path"
    Assert-True (-not ($jsonGate.artifacts_named -contains 'tests/fixtures/service_split/v1/campaign-3.js')) "gate truncated the JSON fixture path to .js"
    Assert-True ($jsonGate.artifacts_missing.Count -eq 0) "gate reported a present JSON fixture as missing"

    # Timeout is bounded, recorded, and blocks acceptance.
    $timeoutJson = & pwsh -NoProfile -File (Join-Path $scriptDir 'verify-milestone-acceptance.ps1') `
        -RoadmapPath $roadmap -MilestoneId M02 -WorkingTree $workingTree -RunTests -CommandTimeoutMs 1000 -Json
    Assert-True ($LASTEXITCODE -eq 1) "timed-out verifier did not block"
    $timeout = $timeoutJson | ConvertFrom-Json
    Assert-True ([bool]$timeout.command_results[0].timed_out) "timeout provenance missing"

    $identityRaw = & pwsh -NoProfile -File (Join-Path $scriptDir 'verify-milestone-acceptance.ps1') -RoadmapPath $roadmap -MilestoneId M01 -WorkingTree $workingTree -BuilderReportPath ($dispatchProv -replace '\.provenance\.json$', '') -Json
    $identity = $identityRaw | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $identity.dispatch_id -ceq $acceptanceContext.dispatch_id -and $identity.provenance_path -ceq $dispatchProv -and $null -eq $identity.independent_acceptance) 'builder report identity surfaces for acceptance row writer without self-acceptance'

    # Final ledger renders stored acceptance and never fabricates implementation.
    $runFolder = Join-Path $tempRoot 'run'
    New-Item -ItemType Directory -Path $runFolder -Force | Out-Null
    $storedPass = [ordered]@{ milestone_id='M01'; status='PASS'; commit_sha=$workingSha; tests='1 fixture passed'; dispatch_id=$acceptanceContext.dispatch_id; provenance_path=$dispatchProv } | ConvertTo-Json -Compress
    Write-Utf8 -Path (Join-Path $runFolder 'acceptance-rows.jsonl') -Content $storedPass
    Write-Utf8 -Path (Join-Path $runFolder 'build-decision-log.md') -Content @'
## M01
downgrade_approved_by: danny
rationale: Framework limitation accepted with visible evidence.
'@
    Write-Utf8 -Path (Join-Path $runFolder 'deferred-findings.md') -Content @'
# Deferred findings

## Known issues

- **M07 F1** (docs, final-milestone): Handoff names the old folder. Where: docs/x.md. Why it does not block: wording only. Fix: next release.
'@
    $ledgerOut = Join-Path $tempRoot 'ledger'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'build-acceptance-ledger.ps1') `
        -RoadmapPath $roadmap -WorkingTree $workingTree -OutDir $ledgerOut -RunFolder $runFolder *> $null
    Assert-True ($LASTEXITCODE -eq 1) "ledger should remain blocked for unstarted M02"
    $ledgerText = Get-Content -Raw -LiteralPath (Join-Path $ledgerOut 'build-acceptance-ledger.md')
    Assert-True ($ledgerText -match '\| M01 \| YES \| YES \| NO \| APPROVED_DOWNGRADE \|') "semantic approval on a machine PASS was not preserved"
    Assert-True ($ledgerText -match '\| M02 \| NO \| NO \| NO \| BLOCKED \|') "unstarted milestone was reported implemented"
    Assert-True ($ledgerText -match '\*\*Known issues shipped:\*\* 1 non-critical' -and $ledgerText -match '\*\*M07 F1\*\*') 'ledger release summary counts and lists known issues'
    Assert-True ((Get-Content -Raw $dispatchProv | ConvertFrom-Json).independent_acceptance -eq $false) 'ledger joins final independent acceptance by dispatch identity including downgrade'

    $recordedHash=(Get-FileHash $dispatchProv).Hash
    & pwsh -NoProfile -File (Join-Path $scriptDir 'build-acceptance-ledger.ps1') -RoadmapPath $roadmap -WorkingTree $workingTree -OutDir $ledgerOut -RunFolder $runFolder -RunTests *> $null
    Assert-True ((Get-FileHash $dispatchProv).Hash -eq $recordedHash) 'RunTests ledger revalidation preserves recorded acceptance provenance'
    $unavailableProv=Join-Path $tempRoot 'unavailable.provenance.json'
    foreach($unfinished in @($false,$true)) {
        if($unfinished) { Write-RouterDispatchEvidence $unavailableProv ([pscustomobject]@{}) $acceptanceContext -Phase started }
        $unavailablePass=[ordered]@{milestone_id='M01';status='PASS';commit_sha=$workingSha;tests='fixture';dispatch_id=$acceptanceContext.dispatch_id;provenance_path=$unavailableProv} | ConvertTo-Json -Compress
        Write-Utf8 -Path (Join-Path $runFolder 'acceptance-rows.jsonl') -Content $unavailablePass
        $unavailableOut=Join-Path $tempRoot ('ledger-unavailable-'+$unfinished)
        $unavailableSummary = & pwsh -NoProfile -File (Join-Path $scriptDir 'build-acceptance-ledger.ps1') -RoadmapPath $roadmap -WorkingTree $workingTree -OutDir $unavailableOut -RunFolder $runFolder
        Assert-True (Test-Path (Join-Path $unavailableOut 'build-acceptance-ledger.md')) "ledger renders with missing/unfinished provenance ($unfinished)"
        Assert-True ((Get-Content (Join-Path $unavailableOut 'build-acceptance-ledger.md') -Raw) -match 'router_acceptance: unknown' -and ($unavailableSummary -join "`n") -match 'Router acceptance: unknown') "A5 ledger missing or unfinished provenance explicitly unknown ($unfinished)"
    }
    $noPathPass=[ordered]@{milestone_id='M01';status='PASS';commit_sha=$workingSha;tests='fixture';dispatch_id=$acceptanceContext.dispatch_id} | ConvertTo-Json -Compress
    Write-Utf8 (Join-Path $runFolder 'acceptance-rows.jsonl') $noPathPass
    $noPathOut=Join-Path $tempRoot 'ledger-no-path'
    $noPathSummary = & pwsh -NoProfile -File (Join-Path $scriptDir 'build-acceptance-ledger.ps1') -RoadmapPath $roadmap -WorkingTree $workingTree -OutDir $noPathOut -RunFolder $runFolder
    Assert-True ((Get-Content (Join-Path $noPathOut 'build-acceptance-ledger.md') -Raw) -match 'router_acceptance: unknown \(provenance_path missing\)' -and ($noPathSummary -join "`n") -match 'Router acceptance: unknown') 'A5 ledger missing provenance_path explicitly unknown'
    $sidecarRecord=Get-Content $dispatchProv -Raw | ConvertFrom-Json -Depth 40 -DateKind String
    Write-Utf8 ($unavailableProv+'.finished.json') ($sidecarRecord | ConvertTo-Json -Depth 40)
    Write-Utf8 (Join-Path $runFolder 'acceptance-rows.jsonl') $unavailablePass
    $sidecarOut=Join-Path $tempRoot 'ledger-sidecar'
    $sidecarSummary = & pwsh -NoProfile -File (Join-Path $scriptDir 'build-acceptance-ledger.ps1') -RoadmapPath $roadmap -WorkingTree $workingTree -OutDir $sidecarOut -RunFolder $runFolder
    Assert-True (($sidecarSummary -join "`n") -notmatch 'Router acceptance: unknown' -and (Get-Content $unavailableProv -Raw | ConvertFrom-Json).finished_utc) 'ledger prefers finished sidecar over started provenance'

    # A named, evidenced check without a verdict must render as blocked under StrictMode.
    $missingStatusRow = [ordered]@{ milestone_id='M01'; status='PASS'; commit_sha=$workingSha; checks=@(@{ name='fixture'; result='observed' }) } | ConvertTo-Json -Depth 10 -Compress
    Write-Utf8 (Join-Path $runFolder 'acceptance-rows.jsonl') $missingStatusRow
    $missingStatusOut = Join-Path $tempRoot 'ledger-missing-check-status'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'build-acceptance-ledger.ps1') -RoadmapPath $roadmap -WorkingTree $workingTree -OutDir $missingStatusOut -RunFolder $runFolder *> $null
    Assert-True ($LASTEXITCODE -eq 1 -and (Test-Path (Join-Path $missingStatusOut 'build-acceptance-ledger.html'))) 'missing check status produces blocked output without crashing'
    $missingStatusLedger = Get-Content -Raw (Join-Path $missingStatusOut 'build-acceptance-ledger.md')
    Assert-True ($missingStatusLedger -match '\| M01 \| YES \| NO \| NO \| BLOCKED \|') 'missing check verdict never counts as passing evidence'

    $storedMissingTests = [ordered]@{ milestone_id='M01'; status='PASS'; commit_sha=$workingSha } | ConvertTo-Json -Compress
    Write-Utf8 -Path (Join-Path $runFolder 'acceptance-rows.jsonl') -Content $storedMissingTests
    $missingTestsOut = Join-Path $tempRoot 'ledger-missing-tests'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'build-acceptance-ledger.ps1') `
        -RoadmapPath $roadmap -WorkingTree $workingTree -OutDir $missingTestsOut -RunFolder $runFolder *> $null
    $missingTestsLedger = Get-Content -Raw -LiteralPath (Join-Path $missingTestsOut 'build-acceptance-ledger.md')
    Assert-True ($missingTestsLedger -match '\| M01 \| YES \| NO \| NO \| BLOCKED \|') "stored PASS without test evidence was accepted"

    $stoppedPass = [ordered]@{ milestone_id='M01'; status='PASS_WITH_RUN_STOP'; commit_sha=$workingSha; tests='1 fixture passed'; run_stop_reason='attempt budget exhausted' } | ConvertTo-Json -Compress
    Write-Utf8 -Path (Join-Path $runFolder 'acceptance-rows.jsonl') -Content $stoppedPass
    $stoppedOut = Join-Path $tempRoot 'ledger-stopped-pass'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'build-acceptance-ledger.ps1') `
        -RoadmapPath $roadmap -WorkingTree $workingTree -OutDir $stoppedOut -RunFolder $runFolder *> $null
    $stoppedLedger = Get-Content -Raw -LiteralPath (Join-Path $stoppedOut 'build-acceptance-ledger.md')
    Assert-True ($stoppedLedger -match '\| M01 \| YES \| NO \| NO \| BLOCKED \|') "PASS_WITH_RUN_STOP was collapsed into a clean PASS"

    # A formatted-but-nonexistent SHA and status-only check cannot fabricate PASS.
    $fakeEvidence = '{"milestone_id":"M01","status":"PASS","commit_sha":"0123456789abcdef0123456789abcdef01234567","checks":[{"status":"PASS"}]}'
    Write-Utf8 -Path (Join-Path $runFolder 'acceptance-rows.jsonl') -Content $fakeEvidence
    $fakeOut = Join-Path $tempRoot 'ledger-fake-evidence'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'build-acceptance-ledger.ps1') `
        -RoadmapPath $roadmap -WorkingTree $workingTree -OutDir $fakeOut -RunFolder $runFolder *> $null
    $fakeLedger = Get-Content -Raw -LiteralPath (Join-Path $fakeOut 'build-acceptance-ledger.md')
    Assert-True ($fakeLedger -match '\| M01 \| NO \| NO \| NO \| BLOCKED \|') "fabricated commit/check evidence was accepted"

    # A per-check downgrade cannot disappear under an overall PASS row.
    $approvedCheck = [ordered]@{ milestone_id='M01'; status='PASS'; commit_sha=$workingSha; checks=@([ordered]@{name='semantic';status='APPROVED_DOWNGRADE';result='known limitation'}) } | ConvertTo-Json -Compress -Depth 5
    Write-Utf8 -Path (Join-Path $runFolder 'acceptance-rows.jsonl') -Content $approvedCheck
    Write-Utf8 -Path (Join-Path $runFolder 'build-decision-log.md') -Content '# no approval'
    $unapprovedOut = Join-Path $tempRoot 'ledger-unapproved-check'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'build-acceptance-ledger.ps1') `
        -RoadmapPath $roadmap -WorkingTree $workingTree -OutDir $unapprovedOut -RunFolder $runFolder *> $null
    $unapprovedLedger = Get-Content -Raw -LiteralPath (Join-Path $unapprovedOut 'build-acceptance-ledger.md')
    Assert-True ($unapprovedLedger -match '\| M01 \| YES \| YES \| NO \| BLOCKED \|') "per-check downgrade disappeared into PASS"

    # Fresh-process intake must not depend on ambient LASTEXITCODE or cwd and must
    # emit the corrected branch contract.
    $intakeOut = Join-Path $tempRoot 'intake'
    $intakeJson = & pwsh -NoProfile -File (Join-Path $scriptDir 'intake-dry-run.ps1') `
        -RepoPath $repoRoot -RoadmapPath $roadmap -OutputDirectory $intakeOut -RunId fixture-run -Json
    Assert-True ($LASTEXITCODE -eq 0) "fresh-process intake failed: $($intakeJson -join ' ')"
    $planText = Get-Content -Raw -LiteralPath (Join-Path $intakeOut 'fixture-run\build-plan.md')
    Assert-True ($planText -match 'integration_branch: build/fixture-run') "intake emitted wrong integration branch"
    Assert-True ($planText -match 'merge_target: main') "intake retained stale dev default"
    & pwsh -NoProfile -File (Join-Path $scriptDir 'intake-dry-run.ps1') `
        -RepoPath $repoRoot -RoadmapPath $roadmap -OutputDirectory $intakeOut -RunId protected `
        -IntegrationBranch main -MergeTarget main -UseExistingIntegrationBranch *> $null
    Assert-True ($LASTEXITCODE -ne 0) "intake allowed the protected merge target as integration branch"
    & pwsh -NoProfile -File (Join-Path $scriptDir 'intake-dry-run.ps1') `
        -RepoPath $repoRoot -RoadmapPath $roadmap -OutputDirectory $intakeOut -RunId missing-resume `
        -ResumeRunId missing-resume *> $null
    Assert-True ($LASTEXITCODE -ne 0) "resume allowed a missing integration branch state carrier"

    # The disjoint integration/chunk namespace must be creatable in real Git and
    # support the same compare-and-swap update dt-build performs per milestone.
    $gitFixture = Join-Path $tempRoot 'git fixture'
    New-Item -ItemType Directory -Path $gitFixture -Force | Out-Null
    & git -C $gitFixture init -q
    & git -C $gitFixture config user.email 'fixture@example.invalid'
    & git -C $gitFixture config user.name 'Fixture'
    Write-Utf8 -Path (Join-Path $gitFixture 'base.txt') -Content 'base'
    & git -C $gitFixture add base.txt
    & git -C $gitFixture commit -q -m 'base'
    & git -C $gitFixture branch -M main
    $baseSha = (& git -C $gitFixture rev-parse HEAD).Trim()
    & pwsh -NoProfile -File (Join-Path $scriptDir 'prepare-integration-branch.ps1') `
        -RepoPath $gitFixture -IntegrationBranch 'build/fixture-run' -MergeTarget main *> $null
    Assert-True ($LASTEXITCODE -eq 0) "integration branch preparer failed"
    & git -C $gitFixture checkout -q -b 'dt-build/fixture-run/m01-chunk' $baseSha
    Write-Utf8 -Path (Join-Path $gitFixture 'chunk.txt') -Content 'chunk'
    & git -C $gitFixture add chunk.txt
    & git -C $gitFixture commit -q -m 'chunk'
    $chunkSha = (& git -C $gitFixture rev-parse HEAD).Trim()
    Push-Location $gitFixture
    try {
        & pwsh -NoProfile -File (Join-Path $scriptDir 'branch-cas-update.ps1') `
            -SourceRef 'dt-build/fixture-run/m01-chunk' -ExpectedTargetSha $baseSha `
            -TargetBranch 'build/fixture-run' -Json *> $null
        Assert-True ($LASTEXITCODE -eq 0) "CAS failed on corrected branch topology"
    }
    finally { Pop-Location }
    Assert-True (((& git -C $gitFixture rev-parse 'build/fixture-run').Trim()) -eq $chunkSha) "CAS did not advance integration branch"

    Push-Location $gitFixture
    try {
        & pwsh -NoProfile -File (Join-Path $scriptDir 'branch-cas-update.ps1') `
            -SourceRef 'dt-build/fixture-run/m01-chunk' -ExpectedTargetSha $baseSha -TargetBranch main -Json *> $null
        Assert-True ($LASTEXITCODE -ne 0) "CAS mutator allowed a protected branch"
    }
    finally { Pop-Location }

    # Explicit project path works from a non-repository directory, including spaces.
    & git -C $gitFixture branch 'build/explicit-path' $baseSha
    Push-Location $tempRoot
    try {
        $cas = & pwsh -NoProfile -File (Join-Path $scriptDir 'branch-cas-update.ps1') -RepoPath $gitFixture `
            -SourceRef $chunkSha -ExpectedTargetSha $baseSha -TargetBranch 'build/explicit-path' -Json
        Assert-True ($LASTEXITCODE -eq 0 -and (($cas -join "`n") | ConvertFrom-Json).pass) 'CAS accepts RepoPath outside any repo'
        & pwsh -NoProfile -File (Join-Path $scriptDir 'branch-cas-update.ps1') -RepoPath $gitFixture `
            -SourceRef $chunkSha -ExpectedTargetSha $baseSha -TargetBranch 'build/explicit-path' -Json *> $null
        Assert-True ($LASTEXITCODE -ne 0) 'explicit RepoPath preserves stale-target protection'
    } finally { Pop-Location }
    Assert-True (((& git -C $gitFixture rev-parse 'build/explicit-path').Trim()) -eq $chunkSha) 'explicit RepoPath updates the project ref'

    # Unapproved attempts above the automatic budget fail before dispatch.
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') `
        -ProjectPath $workingTree -Preflight -Attempt 3 *> $null
    Assert-True ($LASTEXITCODE -ne 0) "Codex wrapper accepted automatic attempt 3"
    # The prompt verify gate applies the same approval rule as the wrappers.
    $verifyRun = Join-Path $tempRoot 'verify-attempt-run'
    New-Item -ItemType Directory -Path $verifyRun -Force | Out-Null
    Write-Utf8 (Join-Path $verifyRun 'approvals.json') '{"awaiting":null,"approvals":[{"operation":"retry-original"}]}'
    $verifyPrompt = Join-Path $tempRoot 'verify-attempt-3.md'
    Write-Utf8 $verifyPrompt "RUN_ID: fixture-run`nchunk_id: fixture-chunk`nattempt: 3`nfixture"
    $denied = (& pwsh -NoProfile -File (Join-Path $scriptDir 'verify-codex-prompt.ps1') -PromptPath $verifyPrompt -Json 2>&1) -join ' '
    Assert-True ($denied -match 'attempt 3 outside the automatic budget') "prompt verify rejects attempt 3 without a recorded approval; exit=$LASTEXITCODE; observed=$denied"
    $allowed = (& pwsh -NoProfile -File (Join-Path $scriptDir 'verify-codex-prompt.ps1') -PromptPath $verifyPrompt -ApprovalOperation 'retry-original' -RunFolder $verifyRun -Json 2>&1) -join ' '
    Assert-True ($allowed -notmatch 'identity: attempt') 'prompt verify accepts attempt 3 with a recorded approval'

    }
    # Wrapper validates report shape, redacts retained output, and preserves
    # failure provenance even when a child never reads stdin.
    $fixtureCodexHome = Join-Path $tempRoot 'codex-home'
    New-Item -ItemType Directory -Path $fixtureCodexHome -Force | Out-Null
    Write-Utf8 -Path (Join-Path $fixtureCodexHome 'models_cache.json') -Content '{"fetched_at":"fixture","models":[{"slug":"gpt-6.1-sol","visibility":"list","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"}]}]}'
    Write-Utf8 -Path (Join-Path $fixtureCodexHome 'auth.json') -Content '{"auth_mode":"fixture"}'
    $env:CODEX_HOME = $fixtureCodexHome
    $fakeCodex = Join-Path $tempRoot 'fake-codex.ps1'
    Write-Utf8 -Path $fakeCodex -Content @'
if ($env:DT_FAKE_ALL_CALLS) { [IO.File]::AppendAllText($env:DT_FAKE_ALL_CALLS, ($args -join '|') + "`n") }
if ($args -contains '--version') { Write-Output 'codex-cli fixture'; exit 0 }
if ($args -contains 'debug') { Get-Content -Raw -LiteralPath (Join-Path $env:CODEX_HOME 'models_cache.json'); exit 0 }
if ($env:DT_FAKE_SELECTION_RELEASE) { while (-not (Test-Path -LiteralPath $env:DT_FAKE_SELECTION_RELEASE)) { Start-Sleep -Milliseconds 100 } }
if ($env:DT_FAKE_CODEX_ARGS) { [IO.File]::WriteAllText($env:DT_FAKE_CODEX_ARGS, ($args -join '|')) }
if ($env:DT_FAKE_LOG_DIR_RECEIPT) { [IO.File]::WriteAllText($env:DT_FAKE_LOG_DIR_RECEIPT, [string]$env:DT_BUILD_LOG_DIR) }
if ($env:DT_BUILD_LEAN_BOOTSTRAP) { throw 'worker inherited coordinator lean bootstrap' }
$outIndex = [Array]::IndexOf([object[]]$args, '--output-last-message')
$outPath = if ($outIndex -ge 0) { [string]$args[$outIndex + 1] } else { '' }
$mode = [string]$env:DT_FAKE_CODEX_MODE
if ($mode -eq 'hang') { Start-Sleep -Seconds 10; exit 0 }
$receivedPrompt=[Console]::In.ReadToEnd()
if ($env:DT_FAKE_PARENT_BARRIER) {
    Set-Content ($env:DT_FAKE_PARENT_BARRIER + '.ready') 1
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while (-not (Test-Path ($env:DT_FAKE_PARENT_BARRIER + '.done'))) {
        if ([DateTime]::UtcNow -ge $deadline) { throw 'parent barrier timeout' }
        Start-Sleep -Milliseconds 50
    }
}
if ($env:DT_FAKE_CREATE_UNTRACKED) {
    [IO.File]::WriteAllText((Join-Path (Get-Location) 'worker-created.txt'), 'worker')
    [IO.File]::WriteAllText((Join-Path (Get-Location) 'worker-ignored.txt'), 'ignored')
}
if ($env:DT_FAKE_EVIDENCE_MODE -eq 'unknown-command') { [IO.File]::WriteAllText((Join-Path (Get-Location) 'unknown-effect.txt'), 'unattributed') }
$commandOutput = ''; $commandExit = 0
if ($env:DT_FAKE_SHELL_COMMAND) {
    $commandOutput = if ($IsWindows) { (& pwsh -NoProfile -Command $env:DT_FAKE_SHELL_COMMAND 2>&1 | Out-String) } else { (& /bin/bash -lc $env:DT_FAKE_SHELL_COMMAND 2>&1 | Out-String) }
    $commandExit = $LASTEXITCODE
}
if($env:DT_FAKE_UNICODE_PROMPT){[IO.File]::WriteAllText($env:DT_FAKE_UNICODE_PROMPT,$receivedPrompt)}
if ($env:DT_FAKE_WORKER_REPORT) { [IO.File]::WriteAllText($env:DT_FAKE_WORKER_REPORT, 'FULL WORKER REPORT') }
if ($mode -eq 'preflight') { [System.IO.File]::WriteAllText($outPath, 'OK'); exit 0 }
if ($mode -eq 'malformed') { [System.IO.File]::WriteAllText($outPath, 'I cannot do that.'); exit 0 }
if ($mode -eq 'blocked') {
    $report = "DT_BUILD_REPORT_VERSION: 3`nRUN_ID: fixture-run`nchunk_id: fixture-chunk`nattempt: 1`nVERDICT:`nBLOCKED`nCHANGED_FILES:`nNONE`nCOMMANDS_AND_RESULTS:`nGet-Content failed: CreateProcess: blocked by policy`nEVIDENCE_PATHS:`nNONE`nUNRESOLVED_BLOCKERS:`nRequired bootstrap read denied by sandbox`nDISCOVERED_ENHANCEMENTS:`nNONE`nCONTINUATION_STATE:`nNONE"
    [IO.File]::WriteAllText($outPath, $report); exit 0
}
$report = @"
DT_BUILD_REPORT_VERSION: 2
RUN_ID: fixture-run
chunk_id: fixture-chunk
attempt: 1
CHANGED_FILES:
NONE
COMMANDS_AND_RESULTS:
NONE
UNRESOLVED_BLOCKERS:
NONE
DISCOVERED_ENHANCEMENTS:
NONE
credential: ghp_abcdefghijklmnopqrstuvwxyz123456
"@
if ($env:DT_FAKE_CHANGED_REPORT) { $report = [IO.File]::ReadAllText($env:DT_FAKE_CHANGED_REPORT) }
if ($env:DT_FAKE_CHANGE_TREE) {
    [IO.File]::WriteAllText((Join-Path (Get-Location) 'tracked.txt'), 'modified')
    [IO.File]::WriteAllText((Join-Path (Get-Location) 'new space.txt'), 'new')
    Remove-Item -LiteralPath (Join-Path (Get-Location) 'deleted.txt')
    & git add tracked.txt deleted.txt
    if ($env:DT_FAKE_COMMIT_TREE) { & git commit -qm worker }
}
[System.IO.File]::WriteAllText($outPath, $report)
if($env:DT_FAKE_UNICODE_TEXT){
    [IO.File]::AppendAllText($outPath,"`n"+$env:DT_FAKE_UNICODE_TEXT)
    [Console]::WriteLine($env:DT_FAKE_UNICODE_TEXT)
    [Console]::Error.WriteLine($env:DT_FAKE_UNICODE_TEXT)
}
[Console]::Error.WriteLine('stream ghp_abcdefghijklmnopqrstuvwxyz123456')
if ($args -contains '--json') {
    if ($env:DT_FAKE_EVIDENCE_MODE -eq 'missing') { exit 0 }
    $threadId = 'fixture'
    if ($env:DT_FAKE_ROLLOUT_SANDBOX) {
        # Real --json mode: the session id is only the thread.started frame; no stderr banner.
        $threadId = [guid]::NewGuid().ToString()
        $sessions = Join-Path $env:CODEX_HOME 'sessions'; [void](New-Item -ItemType Directory -Force $sessions)
        $cdIndex = [Array]::IndexOf([object[]]$args, '--cd'); $modelIndex = [Array]::IndexOf([object[]]$args, '--model')
        @(@{type='session_meta';payload=@{id=$threadId;cwd=[string]$args[$cdIndex + 1]}},
          @{type='turn_context';payload=@{model=[string]$args[$modelIndex + 1];sandbox_policy=@{type=$env:DT_FAKE_ROLLOUT_SANDBOX}}},
          @{type='event_msg';payload=@{type='token_count';info=@{total_token_usage=@{input_tokens=41;output_tokens=9}}}}) |
            ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 8 } | Set-Content -LiteralPath (Join-Path $sessions "rollout-2026-11-27T00-00-00-$threadId.jsonl")
    }
    '{"type":"thread.started","thread_id":"' + $threadId + '"}'
    '{"type":"turn.started"}'
    if ($env:DT_FAKE_INCOMPLETE_EVENTS) { exit 0 }
    if ($env:DT_FAKE_RECOVERED_ERROR) { '{"type":"error","message":"stream disconnected before completion; Reconnecting... 1/5"}' }
    if ($env:DT_FAKE_SHELL_COMMAND) {
        @{type='item.started';item=@{id='shell';type='command_execution';command=$env:DT_FAKE_SHELL_COMMAND;status='in_progress'}} | ConvertTo-Json -Depth 8 -Compress
        @{type='item.completed';item=@{id='shell';type='command_execution';command=$env:DT_FAKE_SHELL_COMMAND;status='completed';aggregated_output=$commandOutput;exit_code=$commandExit}} | ConvertTo-Json -Depth 8 -Compress
    }
    if ($env:DT_FAKE_EVIDENCE_MODE -eq 'unknown-tool') { '{"type":"item.completed","item":{"id":"unknown","type":"unknown_tool"}}' }
    if ($env:DT_FAKE_EVIDENCE_MODE -eq 'unknown-command') { '{"type":"item.completed","item":{"id":"unknown","type":"command_execution","command":"custom-tool inspect","aggregated_output":"ok","exit_code":0}}' }
    if ($env:DT_FAKE_EVIDENCE_MODE -eq 'partial') { '{"type":"item.started","item":{"id":"pending","type":"command_execution","command":"cat parent-concurrent.txt"}}' }
    if ($env:DT_FAKE_WORKER_MUTATION) { '{"type":"item.completed","item":{"id":"patch","type":"file_change","status":"completed","changes":[{"path":"worker-created.txt","kind":"add"}]}}' }
    if ($env:DT_FAKE_AGENT_PROSE) { @{type='item.completed';item=@{id='prose';type='agent_message';text=$env:DT_FAKE_AGENT_PROSE}} | ConvertTo-Json -Compress }
    if ($env:DT_FAKE_TURN_FAILED) {
        @{type='error';message=$env:DT_FAKE_TURN_FAILED} | ConvertTo-Json -Compress
        @{type='turn.failed';error=@{message=$env:DT_FAKE_TURN_FAILED}} | ConvertTo-Json -Compress
        exit 1
    }
    '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}'
    # A real CLI exits 0 after a completed turn whatever its tool commands returned.
    exit 0
}
'@
    $wrapperPrompt = Join-Path $tempRoot 'wrapper-prompt.md'
    Write-Utf8 -Path $wrapperPrompt -Content "RUN_ID: fixture-run`nchunk_id: fixture-chunk`nattempt: 1`nfixture"
    if ($Shard -in @(0,1)) {
    $wrapperOutput = Join-Path $tempRoot 'wrapper-output.md'
    $wrapper = Join-Path $scriptDir 'invoke-codex-chunk.ps1'
    $savedPinVendor = $env:DT_BUILD_RUN_PIN_VENDOR; $savedPinModel = $env:DT_BUILD_RUN_PIN_MODEL
    $allCalls = Join-Path $tempRoot 'guard-cli-calls.txt'
    $env:DT_FAKE_ALL_CALLS = $allCalls
    try {
        $env:DT_BUILD_RUN_PIN_VENDOR = 'codex'; $env:DT_BUILD_RUN_PIN_MODEL = 'gpt-6.1-sol'
        foreach ($reasonLength in @(219, 220, 227)) {
            $reason = 'r' * $reasonLength
            $guardOutput = Join-Path $tempRoot "guard-$reasonLength.md"
            $guardLog = & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $guardOutput -CodexCliPath $fakeCodex -Category routine-coding -Effort medium -SelectionReason $reason -ValidateOnly -Json 2>&1
            if ($reasonLength -eq 219) {
                Assert-True ($LASTEXITCODE -eq 0 -and (($guardLog -join "`n") | ConvertFrom-Json).selection_reason.Length -eq 240) 'effective pinned reason at cap validates'
            } else {
                Assert-True ($LASTEXITCODE -ne 0 -and ((($guardLog -join ' ') -replace '\x1b\[[0-9;]*m', '' -replace '[\s|]+', ' ') -match "effective length $($reasonLength + 21), suffix length 21, cap 240")) "over-cap pinned reason $reasonLength reports all lengths"
            }
            Assert-True (-not (Test-Path $guardOutput) -and -not (Test-Path "$guardOutput.provenance.json")) 'validation creates no output or provenance'
        }
        $guardLog = & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath (Join-Path $tempRoot 'guard-dispatch.md') -CodexCliPath $fakeCodex -Effort medium -SelectionReason ('r' * 227) 2>&1
        Assert-True ($LASTEXITCODE -ne 0 -and ($guardLog -join "`n") -match 'SELECTION_REASON_TOO_LONG' -and -not (Test-Path $allCalls)) 'ordinary dispatch refuses overlong effective reason before any CLI call'
        $env:DT_BUILD_RUN_PIN_VENDOR = ''; $env:DT_BUILD_RUN_PIN_MODEL = ''
        foreach ($badArgs in @(@{Effort='xhigh'}, @{Category='not-a-category'}, @{Difficulty='hard'}, @{Model='not-selectable'})) {
            $checkArgs = @{Category='routine-coding'; Effort='medium'}
            foreach ($k in $badArgs.Keys) { $checkArgs[$k] = $badArgs[$k] }
            & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath (Join-Path $tempRoot 'guard-invalid.md') -CodexCliPath $fakeCodex -SelectionReason 'validate fixture' -ValidateOnly @checkArgs *> $null
            Assert-True ($LASTEXITCODE -ne 0) 'validation runs model, category, effort and difficulty checks'
        }
        Assert-True (-not (Test-Path $allCalls)) 'validate-only never invokes Codex, including catalog refresh'
        foreach ($inside in @((Join-Path $workingTree 'report.md'), (Join-Path $workingTree 'nested/../report.md'), (Join-Path $workingTree.ToUpperInvariant() 'REPORT.md'))) {
            $guardLog = & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $inside -CodexCliPath $fakeCodex -Effort medium -SelectionReason 'path fixture' -AdHoc -ValidateOnly 2>&1
            Assert-True ($LASTEXITCODE -ne 0 -and ($guardLog -join "`n") -match 'CODEX_OUTPUT_IN_PROJECT') 'ad-hoc output containment is normalized and case insensitive'
        }
        & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath (Join-Path $workingTree 'report.md') -CodexCliPath $fakeCodex -Category routine-coding -Effort medium -SelectionReason 'path fixture' -AdHoc -AllowOutputInProject -ValidateOnly *> $null
        Assert-True ($LASTEXITCODE -eq 0) 'explicit in-project opt-in validates'
        $adhocOut = Join-Path $tempRoot 'adhoc-guard.md'
        $capturedPrompt = Join-Path $tempRoot 'adhoc-prompt.txt'
        Write-Utf8 (Join-Path $workingTree '.gitignore') 'worker-ignored.txt'
        Write-Utf8 (Join-Path $workingTree 'already-untracked.txt') 'before'
        $env:DT_FAKE_CREATE_UNTRACKED = '1'; $env:DT_FAKE_UNICODE_PROMPT = $capturedPrompt
        $env:DT_FAKE_CODEX_MODE = 'success'
        $guardLog = & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $adhocOut -CodexCliPath $fakeCodex -Category routine-coding -Effort medium -SelectionReason 'ad-hoc fixture' -AdHoc -MaxFixRounds 5 -Json 2>&1
        $guardExit = $LASTEXITCODE
        $adhocProv = Get-Content -Raw "$adhocOut.provenance.json" | ConvertFrom-Json
        Assert-True ($guardExit -eq 0 -and @($adhocProv.untracked_created).Count -eq 1 -and $adhocProv.untracked_created[0] -match 'worker-created.txt$') 'provenance reports only newly created nonignored untracked files'
        Assert-True (($guardLog -join "`n") -match 'WARNING: ad-hoc worker created untracked paths' -and (Test-Path (Join-Path $workingTree 'worker-created.txt'))) 'ad-hoc warning retains files'
        Assert-True ([IO.File]::ReadAllText($capturedPrompt).Contains('Allow at most 5 fix rounds') -and [IO.File]::ReadAllText($capturedPrompt).Contains('same failing set appears in two consecutive rounds')) 'ad-hoc dispatch receives shared custom fix-round rule'
        Assert-True ([IO.File]::ReadAllText($capturedPrompt).Contains('network/SSH') -and [IO.File]::ReadAllText($capturedPrompt).Contains('git symbolic-ref')) 'ad-hoc Codex receives verification environment and live facts'
        Remove-Item Env:DT_FAKE_CREATE_UNTRACKED -ErrorAction SilentlyContinue
        & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath "$adhocOut.default" -CodexCliPath $fakeCodex -Category routine-coding -Effort medium -SelectionReason 'default ad-hoc fixture' -AdHoc -Json *> $null
        $defaultProv = Get-Content -Raw "$adhocOut.default.provenance.json" | ConvertFrom-Json
        Assert-True ($LASTEXITCODE -eq 0 -and [IO.File]::ReadAllText($capturedPrompt).Contains('Allow at most 2 fix rounds') -and @($defaultProv.untracked_created).Count -eq 0) 'ad-hoc default rule uses two rounds and existing untracked files are excluded'
        Assert-True ((Test-Path "$adhocOut.default") -and -not (Test-Path "$adhocOut.default.final.md") -and -not (Test-Path "$adhocOut.default.last-message.tmp") -and -not $defaultProv.worker_output_kept) 'ad-hoc final message lands at -OutputPath when the worker writes no report there'
        $keptOut = "$adhocOut.kept"
        $env:DT_FAKE_WORKER_REPORT = $keptOut
        try { & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $keptOut -CodexCliPath $fakeCodex -Category routine-coding -Effort medium -SelectionReason 'worker report fixture' -AdHoc -Json *> $null; $keptExit = $LASTEXITCODE }
        finally { Remove-Item Env:DT_FAKE_WORKER_REPORT -ErrorAction SilentlyContinue }
        $keptProv = Get-Content -Raw "$keptOut.provenance.json" | ConvertFrom-Json
        Assert-True ($keptExit -eq 0 -and [IO.File]::ReadAllText($keptOut) -eq 'FULL WORKER REPORT' -and (Test-Path "$keptOut.final.md") -and [IO.File]::ReadAllText("$keptOut.final.md") -ne 'FULL WORKER REPORT' -and $keptProv.worker_output_kept -and $keptProv.final_message_path -and -not (Test-Path "$keptOut.last-message.tmp")) 'ad-hoc keeps a worker-written -OutputPath report and files the final message as .final.md'
        $env:DT_BUILD_PROMPT_MAX_CHARS = [string]((Get-Content -Raw $wrapperPrompt).Length + 1)
        $guardLog = & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath "$adhocOut.too-large" -CodexCliPath $fakeCodex -Effort medium -SelectionReason 'effective prompt fixture' -AdHoc -ValidateOnly 2>&1
        Assert-True ($LASTEXITCODE -ne 0 -and ($guardLog -join "`n") -match 'PROMPT_TOO_LARGE') 'validation checks effective ad-hoc prompt including standing rule'
        Remove-Item Env:DT_BUILD_PROMPT_MAX_CHARS -ErrorAction SilentlyContinue
        Assert-True ($defaultProv.prompt_sha256 -eq (Get-FileHash -LiteralPath $wrapperPrompt -Algorithm SHA256).Hash.ToLowerInvariant() -and $defaultProv.dispatched_prompt_sha256 -and $defaultProv.dispatched_prompt_sha256 -ne $defaultProv.prompt_sha256) 'prompt_sha256 keeps the prompt file bytes; appended rules get dispatched_prompt_sha256'
        Assert-True ([IO.File]::ReadAllText($capturedPrompt).Contains("This prompt file is $((Resolve-Path -LiteralPath $wrapperPrompt).Path)")) 'ad-hoc standing rules name the prompt path and folder'
        foreach ($scrutinyMode in @($false,$true)) {
            & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath "$adhocOut.read-$scrutinyMode" -CodexCliPath $fakeCodex -Category routine-coding -Effort medium -SelectionReason 'read-only environment fixture' -AdHoc -ReadOnly -Scrutiny:$scrutinyMode -Json *> $null
            $readPrompt = [IO.File]::ReadAllText($capturedPrompt)
            Assert-True ($LASTEXITCODE -eq 0 -and $readPrompt.Contains('Do not edit or repair files') -and $readPrompt.Contains('network/SSH') -and -not $readPrompt.Contains('until green') -and -not $readPrompt.Contains('fix them together')) "Codex read-only/scrutiny=$scrutinyMode gets verification without repair instructions"
        }
        $siblingDir = Join-Path $tempRoot 'sibling-prompt'
        New-Item -ItemType Directory -Path $siblingDir -Force | Out-Null
        $siblingPrompt = Join-Path $siblingDir 'brief.md'
        Write-Utf8 $siblingPrompt 'Read release12-prompt.md (beside this prompt) and follow it.'
        $guardLog = & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $siblingPrompt -OutputPath "$adhocOut.sibling" -CodexCliPath $fakeCodex -Category routine-coding -Effort medium -SelectionReason 'sibling fixture' -AdHoc -ValidateOnly 2>&1
        Assert-True ($LASTEXITCODE -ne 0 -and ($guardLog -join "`n") -match 'CODEX_PROMPT_SIBLING_MISSING' -and ($guardLog -join "`n") -match 'release12-prompt\.md') 'ad-hoc refuses a missing sibling named beside the prompt'
        Write-Utf8 (Join-Path $siblingDir 'release12-prompt.md') 'sibling'
        $guardLog = & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $siblingPrompt -OutputPath "$adhocOut.sibling" -CodexCliPath $fakeCodex -Category routine-coding -Effort medium -SelectionReason 'sibling fixture' -AdHoc -ValidateOnly 2>&1
        Assert-True ($LASTEXITCODE -eq 0) "ad-hoc validates when the named sibling exists: $($guardLog -join ' | ')"
        Remove-Item Env:DT_BUILD_PROMPT_MAX_CHARS -ErrorAction SilentlyContinue
    } finally {
        $env:DT_BUILD_RUN_PIN_VENDOR = $savedPinVendor; $env:DT_BUILD_RUN_PIN_MODEL = $savedPinModel
        Remove-Item Env:DT_FAKE_ALL_CALLS, Env:DT_FAKE_CREATE_UNTRACKED, Env:DT_FAKE_UNICODE_PROMPT, Env:DT_BUILD_PROMPT_MAX_CHARS -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath (Join-Path $workingTree '.gitignore'), (Join-Path $workingTree 'already-untracked.txt'), (Join-Path $workingTree 'worker-created.txt'), (Join-Path $workingTree 'worker-ignored.txt') -Force -ErrorAction SilentlyContinue
    }
    # Run pins use the existing fake catalog/CLI and restore caller hints after every case.
    foreach ($pinCase in @('match', 'reason', 'vendor', 'model')) {
        $savedPinVendor = $env:DT_BUILD_RUN_PIN_VENDOR; $savedPinModel = $env:DT_BUILD_RUN_PIN_MODEL
        try {
            $env:DT_BUILD_RUN_PIN_VENDOR = if ($pinCase -eq 'vendor') { 'claude' } else { 'codex' }
            $env:DT_BUILD_RUN_PIN_MODEL = 'gpt-6.1-sol'
            $pinArgs = @{}
            if ($pinCase -eq 'model') { $pinArgs.Model = 'conflicting-model' }
            if ($pinCase -eq 'reason') { $pinArgs.SelectionReason = 'fixture reason' }
            $pinOutput = Join-Path $tempRoot "codex-run-pin-$pinCase.md"
            $env:DT_FAKE_CODEX_MODE = 'success'
            & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $pinOutput -CodexCliPath $fakeCodex -Category routine-coding -Effort medium @pinArgs -Json *> $null
            $pinExit = $LASTEXITCODE
            $pinProv = Get-Content -Raw -LiteralPath "$pinOutput.provenance.json" | ConvertFrom-Json
            if ($pinCase -in @('match', 'reason')) {
                Assert-True ($pinExit -eq 0 -and $pinProv.pass -and $pinProv.resolved_model -eq 'gpt-6.1-sol' -and $pinProv.router_reason -eq 'run pin') "codex pin resolves without Model ($pinCase)"
                $wantReason = if ($pinCase -eq 'reason') { 'fixture reason; run pin gpt-6.1-sol' } else { 'run pin' }
                Assert-True ($pinProv.selection_reason -eq $wantReason) "codex pin records selection reason ($pinCase)"
            } else {
                $wantCode = if ($pinCase -eq 'vendor') { 'RUN_PIN_VENDOR' } else { 'RUN_PIN_MODEL' }
                Assert-True ($pinExit -ne 0 -and $pinProv.pass -eq $false -and $pinProv.failure_category -eq 'environment' -and $pinProv.termination_reason -match "CODEX_INVOKE_FAIL: ${wantCode}:") "codex pin refusal carries failure provenance ($pinCase)"
            }
        } finally { $env:DT_BUILD_RUN_PIN_VENDOR = $savedPinVendor; $env:DT_BUILD_RUN_PIN_MODEL = $savedPinModel }
    }
    $env:DT_FAKE_CODEX_MODE = 'success'
    $env:DT_BUILD_LEAN_BOOTSTRAP = '1'
    $missingReasonOutput = Join-Path $tempRoot 'wrapper-missing-reason.md'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') `
        -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $missingReasonOutput `
        -CodexCliPath $fakeCodex -Tier standard -Effort medium -Attempt 1 -Json *> $null
    Assert-True ($LASTEXITCODE -ne 0) "Codex wrapper allowed a substantive dispatch without -SelectionReason"
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') `
        -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $missingReasonOutput `
        -CodexCliPath $fakeCodex -Tier standard -Effort medium -SelectionReason "line one`nline two" -Attempt 1 -Json *> $null
    Assert-True ($LASTEXITCODE -ne 0) "Codex wrapper allowed a multiline -SelectionReason"
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') `
        -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $wrapperOutput `
        -CodexCliPath $fakeCodex -Tier standard -Effort medium -SelectionReason 'ordinary fixture implementation logic' -Attempt 1 -Json *> $null
    Assert-True ($LASTEXITCODE -eq 0) "mock Codex success path failed"
    Assert-True ($env:DT_BUILD_LEAN_BOOTSTRAP -ceq '1') 'worker removal does not alter the coordinator environment'
    $env:DT_BUILD_LEAN_BOOTSTRAP = $originalLeanBootstrap
    # The Codex fixture stays at report version 2: the transition path is accepted and flagged.
    $codexV2Prov = Get-Content -Raw -LiteralPath "$wrapperOutput.provenance.json" | ConvertFrom-Json
    Assert-True ($codexV2Prov.report_version_warning -eq 'v2') 'Codex v2 report accepted with report_version_warning v2'

    $tierOutput = Join-Path $tempRoot 'codex-tier-normalization.md'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $tierOutput -CodexCliPath $fakeCodex  -Category routine-coding -Effort low -Difficulty HARD -DifficultyReason 'interacting constraints' -SelectionReason 'tier fixture' -Json *> $null
    Assert-True ($LASTEXITCODE -eq 0) 'Codex uppercase difficulty accepted'
    $tierProv = Get-Content -Raw -LiteralPath "$tierOutput.provenance.json" | ConvertFrom-Json
    Assert-True ($tierProv.difficulty -ceq 'hard' -and $tierProv.difficulty_reason -eq 'interacting constraints') 'Codex provenance normalizes uppercase difficulty'
    foreach ($invalid in @(@{Category='routine-coding';Difficulty='hard'}, @{Category='invalid-category';Difficulty='standard'})) {
        $badInputLog = Join-Path $tempRoot 'codex-bad-router-input.log'
        & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $tierOutput -CodexCliPath $fakeCodex  -Effort low -SelectionReason 'tier fixture' @invalid -Json *> $badInputLog
        Assert-True ($LASTEXITCODE -ne 0 -and (Get-Content -Raw -LiteralPath $badInputLog) -match 'CODEX_INVOKE_FAIL:') 'Codex router validation retains invocation failure prefix'
    }

    $retained = Get-Content -Raw -LiteralPath $wrapperOutput
    Assert-True ($retained -notmatch 'ghp_') "retained chunk output leaked a credential"
    Assert-True ($retained -match '\[REDACTED-SECRET\]') "retained chunk output was not redacted"
    $wrapperProv = Get-Content -Raw -LiteralPath "$wrapperOutput.provenance.json" | ConvertFrom-Json
    Assert-True ([string]$wrapperProv.selection_reason -eq 'ordinary fixture implementation logic') "Codex provenance omitted selection reason"
    Assert-True ([string]$wrapperProv.disclosure_line -match '^MODEL_SELECTION: fixture-chunk -> gpt-6\.1-sol \(routine-coding, effort medium\): ordinary fixture implementation logic; router: .+$') "Codex provenance omitted canonical disclosure line"

    $codexArgsLog = Join-Path $tempRoot 'codex-effort-args.txt'; $env:DT_FAKE_CODEX_ARGS = $codexArgsLog
    $lowCodexOutput = Join-Path $tempRoot 'codex-effort-low.md'
    $logReceipt = Join-Path $tempRoot 'codex-log-dir.txt'; $env:DT_FAKE_LOG_DIR_RECEIPT = $logReceipt
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $lowCodexOutput -CodexCliPath $fakeCodex -Category routine-coding -Effort low -SelectionReason 'effort argument fixture' -Json *> $null
    Remove-Item Env:DT_FAKE_LOG_DIR_RECEIPT
    $codexLogDir = if (Test-Path -LiteralPath $logReceipt) { [IO.File]::ReadAllText($logReceipt) } else { '' }
    Assert-True ($codexLogDir -eq [IO.Path]::GetFullPath((Join-Path $tempRoot 'logs')) -and (Test-Path -LiteralPath $codexLogDir -PathType Container) -and -not $codexLogDir.StartsWith([IO.Path]::GetFullPath($workingTree))) "B2 fix 8: Codex builder gets DT_BUILD_LOG_DIR beside its report, outside the worktree ($codexLogDir)"
    Assert-True ($LASTEXITCODE -eq 0 -and (Get-Content -Raw -LiteralPath $codexArgsLog) -match 'model_reasoning_effort="low"') 'Codex passes explicit low effort to CLI'
    $lowCodexProv = Get-Content -Raw -LiteralPath "$lowCodexOutput.provenance.json" | ConvertFrom-Json
    Assert-True ($lowCodexProv.effort -eq 'low' -and $lowCodexProv.reasoning_effort -eq 'low' -and $lowCodexProv.disclosure_line -match 'effort low') 'Codex effort provenance and disclosure'
    $builderLaunch = Get-Content -Raw -LiteralPath $codexArgsLog
    Assert-True ($builderLaunch -match 'default_permissions=":danger-full-access"' -and $builderLaunch -notmatch 'workspace-write') 'Codex builders run with full access on every platform (git commits, package indexes)'
    $missingEffortLog = Join-Path $tempRoot 'codex-missing-effort.log'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $lowCodexOutput -CodexCliPath $fakeCodex -SelectionReason 'effort argument fixture' -Json *> $missingEffortLog
    Assert-True ($LASTEXITCODE -ne 0 -and (Get-Content -Raw -LiteralPath $missingEffortLog) -match '-Effort' -and @(Get-Content -LiteralPath $missingEffortLog).Count -eq 1) 'Codex missing -Effort fails closed with one line'
    foreach ($reviewMode in @('ReadOnly','Scrutiny','Preflight')) {
        $extra = if ($reviewMode -eq 'Preflight') { @{Preflight=$true} } else { @{ReadOnly=$true; Scrutiny=($reviewMode -eq 'Scrutiny')} }
        $env:DT_FAKE_CODEX_MODE = if ($reviewMode -eq 'Preflight') { 'preflight' } else { 'success' }
        & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $lowCodexOutput -CodexCliPath $fakeCodex -Category routine-coding -Effort low -SelectionReason 'read-only launch fixture' @extra -Json *> $null
        $launch = Get-Content -Raw -LiteralPath $codexArgsLog
        Assert-True ($LASTEXITCODE -eq 0 -and $launch -match '--sandbox\|read-only\|' -and $launch -match 'web_search="disabled"') "$reviewMode keeps read-only permissions and disables web search"
        Assert-True ($launch -notmatch 'danger-full-access|workspace-write|--add-dir|--approve-for-me|--dangerously-bypass|--ignore-rules') "$reviewMode never selects writable or unsandboxed execution"
        if ($env:OS -eq 'Windows_NT') { Assert-True ($launch -match 'windows.sandbox="mxc"') "$reviewMode explicitly selects MXC on Windows" }
    }
    $env:DT_FAKE_CODEX_MODE = 'blocked'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $lowCodexOutput -CodexCliPath $fakeCodex -Category routine-coding -Effort low -SelectionReason 'blocked report fixture' -ReadOnly -Json *> $null
    $blockedExit = $LASTEXITCODE
    $blockedProv = Get-Content -Raw -LiteralPath "$lowCodexOutput.provenance.json" | ConvertFrom-Json
    Assert-True ($blockedExit -ne 0 -and -not $blockedProv.pass -and $blockedProv.failure_category -eq 'environment' -and $blockedProv.failure_detail -eq 'sandbox_process_blocked') 'valid BLOCKED report with zero CLI exit becomes a specific environment failure'
    Assert-True ($null -eq $blockedProv.diagnosis -and $null -eq $blockedProv.backup_pick) 'sandbox denial does not enter vendor diagnosis or switch models'
    . (Join-Path $repoRoot 'scripts/invoke-codex-process.ps1')
    Assert-True ($null -eq (Get-CodexBlockedReportDetail "VERDICT: PASS`nCOMMANDS_AND_RESULTS:`nWrite probe: CreateProcess blocked by policy`nUNRESOLVED_BLOCKERS:`nNONE")) 'successful denial probe is not a blocked review'
    Assert-True ($null -eq (Get-CodexBlockedReportDetail "VERDICT: PASS`nCOMMANDS_AND_RESULTS:`nBLOCKED: write probe CreateProcess blocked by policy`nUNRESOLVED_BLOCKERS:`nNONE")) 'PASS verdict wins over an expected BLOCKED write-probe line'
    Assert-True ((Get-CodexBlockedReportDetail "BLOCKED: required bootstrap Get-Content failed with CreateProcess: blocked by policy") -eq 'sandbox_process_blocked') 'ad-hoc bootstrap denial is classified'
    Assert-True ((Get-CodexBlockedReportDetail "UNRESOLVED_BLOCKERS:`nGet-FileHash rejected: blocked by policy`nDISCOVERED_ENHANCEMENTS:`nNONE") -eq 'sandbox_process_blocked') 'legacy unresolved read denial is classified'
    Assert-True ((Get-CodexBlockedReportDetail "VERDICT: BLOCKED`nRequired tool unavailable in sandbox") -eq 'sandbox_tool_denied') 'other required sandbox tool denials are environment failures'
    Assert-True ($null -eq (Get-CodexBlockedReportDetail "VERDICT: BLOCKED`nDesign decision needed")) 'non-environment blockers retain their existing treatment'
    $contentBlocked = "DT_BUILD_REPORT_VERSION: 3`nRUN_ID: core-durability-20260922`nchunk_id: m05-review-selection-reason-environment-recovery`nattempt: 1`nVERDICT:`nBLOCKED`nCHANGED_FILES:`nD:\run\milestones\M05\vm291-environment-recovery\source-preparation-BLOCKED.json`nUNRESOLVED_BLOCKERS:`nParent seal member count differs from the brief; source preparation not attempted."
    Assert-True ($null -eq (Get-CodexBlockedReportDetail $contentBlocked)) 'chunk ids and changed-file paths containing environment/BLOCKED are not sandbox denials'
    Assert-True ((Get-CodexBlockedReportDetail ($contentBlocked + "`nThe sandbox denied Get-ChildItem on the run folder.")) -eq 'sandbox_tool_denied') 'a real denial line after the header is still classified'
    Assert-True ((Get-CodexBlockedReportDetail "VERDICT: BLOCKED`nCHANGED_FILES:`nNONE`nUNRESOLVED_BLOCKERS:`nshell CreateProcess rejected by the sandbox") -eq 'sandbox_process_blocked') 'process denial in blockers is still classified'
    Assert-True ((@(Get-CodexReadOnlySandboxArguments -OnWindows $false) -join '|') -eq '--sandbox|read-only|-c|web_search="disabled"') 'non-Windows reviews do not receive a Windows implementation override'
    Remove-Item Env:DT_FAKE_CODEX_ARGS

    # Real wrapper: an independent parent changes the same existing tracked file
    # while the read-only worker is active. Complete worker evidence attributes no writes.
    $parentFile = Join-Path $workingTree 'parent-concurrent.txt'
    $env:DT_FAKE_CODEX_MODE = 'success'
    Write-Utf8 $parentFile 'baseline'
    & git -C $workingTree add -- parent-concurrent.txt
    & git -C $workingTree commit -m 'fixture parent baseline' *> $null
    $barrier = Join-Path $tempRoot 'parent-barrier'
    $env:DT_FAKE_PARENT_BARRIER = $barrier
    $env:DT_FAKE_SHELL_COMMAND = if ($IsWindows) { 'Get-Content parent-concurrent.txt' } else { 'rg ''a > b|->'' parent-concurrent.txt 2>/dev/null; cat parent-concurrent.txt >/dev/null' }
    $parentCode = @'
$ErrorActionPreference='Stop'
$deadline=[DateTime]::UtcNow.AddSeconds(60)
while (-not (Test-Path '__BARRIER__.ready')) { if ([DateTime]::UtcNow -ge $deadline) { throw 'worker not ready' }; Start-Sleep -Milliseconds 50 }
Add-Content '__FILE__' 'parent changed existing file'
Set-Content '__FILE__.untracked' 'parent screenshot'
Set-Content '__BARRIER__.done' 1
'@
    $parentCode = $parentCode.Replace('__BARRIER__',$barrier.Replace("'","''")).Replace('__FILE__',$parentFile.Replace("'","''"))
    $encodedParent = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($parentCode))
    $parentProcess = Start-Process (Join-Path $PSHOME 'pwsh') -ArgumentList @('-NoProfile','-EncodedCommand',$encodedParent) -PassThru
    try {
        $parentOutput = Join-Path $tempRoot 'parent-concurrent-report.md'
        & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $parentOutput -CodexCliPath $fakeCodex -Category routine-coding -Effort low -SelectionReason 'parent attribution fixture' -ReadOnly -Json *> $null
        $wrapperExit = $LASTEXITCODE
        Assert-True ($parentProcess.WaitForExit(30000) -and $parentProcess.ExitCode -eq 0 -and $wrapperExit -eq 0) 'unrelated parent same-existing-file changes do not reject readonly report'
        Assert-True ((Get-Content -Raw $parentFile) -match 'parent changed existing file') 'parent edit preserved'
        $parentProv = Get-Content -Raw "$parentOutput.provenance.json" | ConvertFrom-Json
        Assert-True ($parentProv.readonly_workspace_delta.detected -and $parentProv.readonly_worker_evidence.complete -and $parentProv.readonly_worker_evidence.writes.Count -eq 0) 'actual concurrent workspace delta retained as diagnostics without worker attribution'
    } finally {
        if (-not $parentProcess.HasExited) { $parentProcess.Kill($true); $parentProcess.WaitForExit() }
        $parentProcess.Dispose()
        Remove-Item Env:DT_FAKE_PARENT_BARRIER -ErrorAction SilentlyContinue
        Remove-Item Env:DT_FAKE_SHELL_COMMAND -ErrorAction SilentlyContinue
    }
    $env:DT_FAKE_WORKER_MUTATION = '1'
    $env:DT_FAKE_CREATE_UNTRACKED = '1'
    try {
        & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $parentOutput -CodexCliPath $fakeCodex -Category routine-coding -Effort low -SelectionReason 'mutation attribution fixture' -ReadOnly -Json *> $null
        $mutationProv = Get-Content -Raw "$parentOutput.provenance.json" | ConvertFrom-Json
        Assert-True ($LASTEXITCODE -ne 0 -and $mutationProv.termination_reason -match 'CODEX_READONLY_VIOLATION') 'actual worker write plus file_change evidence rejected'
    } finally { Remove-Item Env:DT_FAKE_WORKER_MUTATION, Env:DT_FAKE_CREATE_UNTRACKED -ErrorAction SilentlyContinue }

    if (-not $IsWindows) {
        $env:DT_FAKE_SHELL_COMMAND = 'python3 -c "open(''worker-shell-only.txt'', ''w'').write(''worker'')"'
        try {
            & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $parentOutput -CodexCliPath $fakeCodex -Category routine-coding -Effort low -SelectionReason 'shell-only mutation fixture' -ReadOnly -Json *> $null
            $shellProv = Get-Content -Raw "$parentOutput.provenance.json" | ConvertFrom-Json
            Assert-True ($LASTEXITCODE -ne 0 -and (Test-Path (Join-Path $workingTree 'worker-shell-only.txt')) -and $shellProv.termination_reason -match 'CODEX_READONLY_VIOLATION' -and ($shellProv.readonly_worker_evidence.writes -join '') -notmatch 'file_change') 'real shell-only worker mutation rejected without file_change event'
        } finally { Remove-Item Env:DT_FAKE_SHELL_COMMAND -ErrorAction SilentlyContinue }
    }
    foreach ($mode in @('missing','partial','unknown-tool','unknown-command')) {
        $env:DT_FAKE_EVIDENCE_MODE = $mode
        try {
            & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $parentOutput -CodexCliPath $fakeCodex -Category routine-coding -Effort low -SelectionReason 'unsupported evidence fixture' -ReadOnly -Json *> $null
            $unsupportedExit = $LASTEXITCODE
            $unsupportedProv = Get-Content -Raw "$parentOutput.provenance.json" | ConvertFrom-Json
            if ($mode -eq 'unknown-command') {
                # A complete record of an opaque program is not missing evidence: the enforced
                # sandbox bounds it, and another process's workspace delta stays diagnostic.
                Assert-True ($unsupportedExit -eq 0 -and $unsupportedProv.readonly_worker_evidence.complete -and $unsupportedProv.readonly_workspace_delta.detected -and $unsupportedProv.readonly_worker_evidence.writes.Count -eq 0 -and @($unsupportedProv.readonly_worker_evidence.opaque_commands) -contains 'custom-tool inspect') 'complete opaque command plus unrelated workspace delta is accepted and recorded, not blamed'
            } else {
                Assert-True ($unsupportedExit -ne 0 -and $unsupportedProv.termination_reason -match 'CODEX_READONLY_EVIDENCE_INCOMPLETE') "real wrapper rejects $mode evidence"
            }
        } finally { Remove-Item Env:DT_FAKE_EVIDENCE_MODE -ErrorAction SilentlyContinue }
    }
    $roRun = { param([string]$Reason, [string[]]$Extra = @()) & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $parentOutput -CodexCliPath $fakeCodex -Category routine-coding -Effort low -SelectionReason $Reason -ReadOnly -Json @Extra *> $null; $code = $LASTEXITCODE; [pscustomobject]@{ exit = $code; prov = (Get-Content -Raw "$parentOutput.provenance.json" | ConvertFrom-Json) } }
    if (-not $IsWindows) {
        # Real executions of the worker rule's required bootstrap reads and observed reads.
        $env:DT_FAKE_SHELL_COMMAND = 'git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null; git branch --show-current; git rev-parse HEAD; git status --short; pwd; env | rg -c ''PATH''; nl -ba parent-concurrent.txt | sed -n ''1,5p''; rg -n "file$" parent-concurrent.txt || true'
        try {
            $bootstrap = & $roRun 'bootstrap read fixture'
            Assert-True ($bootstrap.exit -eq 0 -and $bootstrap.prov.readonly_worker_evidence.complete -and $bootstrap.prov.readonly_worker_evidence.writes.Count -eq 0 -and -not @($bootstrap.prov.readonly_worker_evidence.opaque_commands).Count) 'required git bootstrap reads, env pipeline and quoted regex anchor pass the real wrapper'
        } finally { Remove-Item Env:DT_FAKE_SHELL_COMMAND -ErrorAction SilentlyContinue }
        # Actual writes by the (unsandboxed) fixture worker through a shell redirect, and a
        # sandbox-style read-only-file-system denial from an opaque program.
        $env:DT_FAKE_SHELL_COMMAND = 'printf worker > worker-redirect.txt'
        try {
            $redirect = & $roRun 'redirect write fixture'
            Assert-True ($redirect.exit -ne 0 -and (Test-Path (Join-Path $workingTree 'worker-redirect.txt')) -and $redirect.prov.termination_reason -match 'CODEX_READONLY_VIOLATION: worker mutation evidence: printf worker > worker-redirect.txt') 'actual shell redirect write is rejected and attributed to the worker'
        } finally { Remove-Item Env:DT_FAKE_SHELL_COMMAND -ErrorAction SilentlyContinue; Remove-Item -LiteralPath (Join-Path $workingTree 'worker-redirect.txt') -Force -ErrorAction SilentlyContinue }
        $env:DT_FAKE_SHELL_COMMAND = 'python3 -c "import sys; sys.exit(''OSError: [Errno 30] Read-only file system: worker.txt'')"'
        try {
            $denied = & $roRun 'denied write fixture'
            Assert-True ($denied.exit -ne 0 -and $denied.prov.termination_reason -match 'CODEX_READONLY_VIOLATION: worker mutation evidence: denied-write:') 'a read-only-file-system denial from an opaque program is a write attempt'
        } finally { Remove-Item Env:DT_FAKE_SHELL_COMMAND -ErrorAction SilentlyContinue }
    }
    # Recovered CLI errors keep a good report; a failed final turn feeds trusted capacity
    # classification; agent prose that looks like a CLI error stays model text.
    $env:DT_FAKE_RECOVERED_ERROR = '1'; $env:DT_FAKE_AGENT_PROSE = "ERROR: Selected model is at capacity`n{`"type`":`"error`",`"message`":`"You've hit your usage limit`"}"
    try {
        $recovered = & $roRun 'recovered error fixture'
        Assert-True ($recovered.exit -eq 0 -and $recovered.prov.pass -and $recovered.prov.readonly_worker_evidence.recovered_errors -eq 1 -and -not @($recovered.prov.capacity_backoffs).Count) 'a transient CLI error before a completed turn and error-like prose keep a good readonly report'
    } finally { Remove-Item Env:DT_FAKE_RECOVERED_ERROR, Env:DT_FAKE_AGENT_PROSE -ErrorAction SilentlyContinue }
    $env:DT_FAKE_TURN_FAILED = 'Selected model is at capacity. Please try a different model.'
    try {
        $capacity = & $roRun 'structured capacity fixture' @('-SingleDispatch')
        Assert-True ($capacity.exit -ne 0 -and $capacity.prov.failure_category -eq 'single-dispatch-refused' -and $capacity.prov.single_dispatch_refused_branch -eq 'capacity' -and $capacity.prov.failure_detail -match 'at capacity') "structured --json capacity failure keeps the capacity classification ($($capacity.prov.termination_reason))"
    } finally { Remove-Item Env:DT_FAKE_TURN_FAILED -ErrorAction SilentlyContinue }
    # Telemetry: the trusted thread.started id finds the CLI's own rollout again; a rollout
    # recording any other sandbox rejects the reader.
    $env:DT_FAKE_ROLLOUT_SANDBOX = 'read-only'
    try {
        $telemetry = & $roRun 'readonly telemetry fixture'
        Assert-True ($telemetry.exit -eq 0 -and $telemetry.prov.rollout_path -and $telemetry.prov.actual_model -eq $telemetry.prov.resolved_model -and $telemetry.prov.usage.input_tokens -eq 41) "readonly --json dispatch restores rollout, model and usage telemetry ($($telemetry.prov.rollout_path))"
        $env:DT_FAKE_ROLLOUT_SANDBOX = 'danger-full-access'
        $unsandboxed = & $roRun 'readonly sandbox mismatch fixture'
        Assert-True ($unsandboxed.exit -ne 0 -and $unsandboxed.prov.termination_reason -match 'CODEX_READONLY_SANDBOX_MISMATCH') 'a reader the CLI recorded as writable is rejected'
    } finally { Remove-Item Env:DT_FAKE_ROLLOUT_SANDBOX -ErrorAction SilentlyContinue }

    . (Join-Path $scriptDir 'readonly-worker-evidence.ps1')
    Assert-True (-not (Get-ReadOnlyWorkerEvidence '{"type":"thread.started"}').complete) 'incomplete worker evidence fails closed'
    Assert-True (-not (Get-ReadOnlyWorkerEvidence "not JSON").complete) 'malformed worker evidence fails closed'
    foreach ($badId in @($null,3)) {
        $badEvents = @(
            @{type='thread.started';thread_id='fixture'},@{type='turn.started'},
            @{type='item.completed';item=@{id=$badId;type='command_execution';command='cat x';exit_code=0;aggregated_output=''}},
            @{type='turn.completed';usage=@{input_tokens=1;output_tokens=1}}
        ) | ForEach-Object { $_ | ConvertTo-Json -Depth 8 -Compress }
        Assert-True (-not (Get-ReadOnlyWorkerEvidence ($badEvents -join "`n")).complete) 'malformed item ID is incomplete evidence without throwing'
    }
    foreach ($case in @(
        @{ Command='rg Set-Content source.ps1'; Output='read-only file system'; Exit=0; Complete=$true; Writes=0 },
        @{ Command='Set-Content source.ps1 changed'; Output='Permission denied'; Exit=1; Complete=$true; Writes=1 },
        @{ Command='python3 helper.py'; Output='Permission denied'; Exit=1; Complete=$true; Writes=0 },
        @{ Command='cat source.ps1 2>/dev/null'; Output=''; Exit=0; Complete=$true; Writes=0 },
        @{ Command='cat source.ps1 >/dev/null'; Output=''; Exit=0; Complete=$true; Writes=0 },
        @{ Command='rg "a>b|a > b|->" source.ps1'; Output=''; Exit=0; Complete=$true; Writes=0 },
        @{ Command='/bin/bash -lc ''rg "a>b|->" source.ps1 2>/dev/null'''; Output=''; Exit=0; Complete=$true; Writes=0 },
        @{ Command='cat source.ps1 >project.txt'; Output='Permission denied'; Exit=1; Complete=$true; Writes=1 },
        @{ Command='touch source.ps1'; Output=''; Exit=0; Complete=$true; Writes=1 },
        @{ Command='cp a b'; Output=''; Exit=0; Complete=$true; Writes=1 },
        @{ Command='mv a b'; Output=''; Exit=0; Complete=$true; Writes=1 },
        @{ Command='rm a'; Output=''; Exit=0; Complete=$true; Writes=1 },
        @{ Command='sed -i s/a/b/ source.ps1'; Output=''; Exit=0; Complete=$true; Writes=1 },
        @{ Command='echo x | tee project.txt'; Output=''; Exit=0; Complete=$true; Writes=1 },
        @{ Command='python3 -c "open(''p'',''w'').write(''x'')"'; Output='PermissionError: [Errno 13]'; Exit=1; Complete=$true; Writes=1 },
        @{ Command='custom-tool inspect'; Output=''; Exit=0; Complete=$true; Writes=0 },
        @{ Command='./rg inspect'; Output='I did not write'; Exit=0; Complete=$true; Writes=0 },
        @{ Command="cat source.ps1`ntouch project.txt"; Output=''; Exit=0; Complete=$true; Writes=1 }
    )) {
        $events = @(
            @{type='thread.started';thread_id='fixture'}, @{type='turn.started'},
            @{type='item.completed';item=@{id='command';type='command_execution';command=$case.Command;aggregated_output=$case.Output;exit_code=$case.Exit}},
            @{type='turn.completed';usage=@{input_tokens=1;output_tokens=1}}
        ) | ForEach-Object { $_ | ConvertTo-Json -Depth 8 -Compress }
        $receipt = Get-ReadOnlyWorkerEvidence ($events -join "`n")
        Assert-True ($receipt.complete -eq $case.Complete -and $receipt.writes.Count -eq $case.Writes) "worker command evidence: $($case.Command)"
    }
    $env:DT_FAKE_INCOMPLETE_EVENTS = '1'
    try {
        & pwsh -NoProfile -File $wrapper -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $parentOutput -CodexCliPath $fakeCodex -Category routine-coding -Effort low -SelectionReason 'incomplete attribution fixture' -ReadOnly -Json *> $null
        $incompleteProv = Get-Content -Raw "$parentOutput.provenance.json" | ConvertFrom-Json
        Assert-True ($LASTEXITCODE -ne 0 -and $incompleteProv.termination_reason -match 'CODEX_READONLY_EVIDENCE_INCOMPLETE') 'real wrapper rejects incomplete worker stream even with valid report'
    } finally { Remove-Item Env:DT_FAKE_INCOMPLETE_EVENTS -ErrorAction SilentlyContinue }
    # Settle only this fixture's edits before later write-lane report-shape cases.
    # Keep the parent edit; remove the three files these controlled fixtures created.
    & git -C $workingTree add -- parent-concurrent.txt
    & git -C $workingTree commit -m 'fixture preserve concurrent parent edit' *> $null
    Remove-Item -LiteralPath "$parentFile.untracked", (Join-Path $workingTree 'worker-created.txt'), (Join-Path $workingTree 'worker-ignored.txt') -Force
    Remove-Item -LiteralPath (Join-Path $workingTree 'worker-shell-only.txt') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $workingTree 'unknown-effect.txt') -Force -ErrorAction SilentlyContinue

    $env:DT_FAKE_CODEX_MODE = 'preflight'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') -ProjectPath $workingTree -OutputPath (Join-Path $tempRoot 'codex-preflight.md') -CodexCliPath $fakeCodex -Category routine-coding -Preflight -Json *> $null
    Assert-True ($LASTEXITCODE -eq 0) 'Codex preflight works without -Effort'

    $env:DT_FAKE_CODEX_MODE = 'malformed'
    $malformedOutput = Join-Path $tempRoot 'wrapper-malformed.md'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') `
        -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $malformedOutput `
        -CodexCliPath $fakeCodex -Tier standard -Effort medium -SelectionReason 'ordinary fixture implementation logic' -Attempt 1 -Json *> $null
    Assert-True ($LASTEXITCODE -ne 0) "malformed Codex output was accepted"
    $malformedProv = Get-Content -Raw -LiteralPath "$malformedOutput.provenance.json" | ConvertFrom-Json
    Assert-True (-not [bool]$malformedProv.pass) "malformed-output failure provenance claimed PASS"

    $env:DT_FAKE_CODEX_MODE = 'hang'
    $hangPrompt = Join-Path $tempRoot 'wrapper-hang-prompt.md'
    Write-Utf8 -Path $hangPrompt -Content ("RUN_ID: fixture-run`nchunk_id: fixture-chunk`nattempt: 1`n" + ('x' * 300000))
    $hangOutput = Join-Path $tempRoot 'wrapper-hang.md'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') `
        -ProjectPath $workingTree -PromptPath $hangPrompt -OutputPath $hangOutput `
        -CodexCliPath $fakeCodex -Tier standard -Effort medium -SelectionReason 'ordinary fixture implementation logic' -Attempt 1 -TimeoutMs 1000 -Json *> $null
    Assert-True ($LASTEXITCODE -ne 0) "non-reading Codex child escaped timeout"
    $hangProv = Get-Content -Raw -LiteralPath "$hangOutput.provenance.json" | ConvertFrom-Json
    Assert-True (-not [bool]$hangProv.pass) "timeout failure provenance claimed PASS"
    Assert-True ([string]$hangProv.termination_reason -match 'TIMEOUT') "timeout failure provenance lacked termination reason"
    $oversizedPrompt = Join-Path $tempRoot 'wrapper-oversized-prompt.md'
    Write-Utf8 -Path $oversizedPrompt -Content ("RUN_ID: fixture-run`nchunk_id: fixture-chunk`nattempt: 1`n" + ('x' * 400001))
    $oversizedOutput = Join-Path $tempRoot 'wrapper-oversized.md'; $oversizedLog = Join-Path $tempRoot 'wrapper-oversized.log'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-codex-chunk.ps1') `
        -ProjectPath $workingTree -PromptPath $oversizedPrompt -OutputPath $oversizedOutput `
        -CodexCliPath $fakeCodex -Tier standard -Effort medium -SelectionReason 'ordinary fixture implementation logic' -Attempt 1 -TimeoutMs 1000 -Json *> $oversizedLog
    Assert-True ($LASTEXITCODE -ne 0) "oversized Codex prompt was accepted"
    Assert-True ((Get-Content -Raw -LiteralPath $oversizedLog) -match 'PROMPT_TOO_LARGE') "oversized Codex prompt failure lacked size guard reason"
    Remove-Item Env:DT_FAKE_CODEX_MODE -ErrorAction SilentlyContinue

    # Claude-lane wrapper mirrors the Codex wrapper contract: attempt cap,
    # report-shape validation, and redaction of retained output.
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-claude-chunk.ps1') `
        -ProjectPath $workingTree -Preflight -Attempt 3 *> $null
    Assert-True ($LASTEXITCODE -ne 0) "Claude wrapper accepted automatic attempt 3"

    }
    $fakeClaude = Join-Path $tempRoot 'fake-claude.ps1'
    Write-Utf8 -Path $fakeClaude -Content @'
if ($args -contains '--version') { Write-Output 'claude-cli fixture'; exit 0 }
if ($env:DT_FAKE_SETTINGS_RECEIPT) {
    $settingsIndex = [array]::IndexOf($args, '--settings')
    if ($settingsIndex -lt 0 -or -not (Test-Path -LiteralPath $args[$settingsIndex+1])) { throw 'missing settings' }
    [IO.File]::WriteAllText($env:DT_FAKE_SETTINGS_RECEIPT, $args[$settingsIndex+1])
    if ($env:DT_FAKE_CLAUDE_MODE -eq 'exit') { exit 9 }
    if ($env:DT_FAKE_CLAUDE_MODE -eq 'timeout') { Start-Sleep -Seconds 30; exit 8 }
}

if ($env:DT_FAKE_SELECTION_RELEASE) { while (-not (Test-Path -LiteralPath $env:DT_FAKE_SELECTION_RELEASE)) { Start-Sleep -Milliseconds 100 } }
if ($env:DT_FAKE_CLAUDE_ARGS) { [System.IO.File]::WriteAllText($env:DT_FAKE_CLAUDE_ARGS, ($args -join '|')) }
if ($env:DT_FAKE_LEAN_RECEIPT) { [IO.File]::WriteAllText($env:DT_FAKE_LEAN_RECEIPT, [string]$env:CLAUDE_CODE_DISABLE_CLAUDE_MDS) }
if ($env:DT_FAKE_LOG_DIR_RECEIPT) { [IO.File]::WriteAllText($env:DT_FAKE_LOG_DIR_RECEIPT, [string]$env:DT_BUILD_LOG_DIR) }
$receivedPrompt=[Console]::In.ReadToEnd()
if($env:DT_FAKE_UNICODE_PROMPT){[IO.File]::WriteAllText($env:DT_FAKE_UNICODE_PROMPT,$receivedPrompt)}
$mode = [string]$env:DT_FAKE_CLAUDE_MODE
$ranModel = if ($mode -eq 'wrongmodel') { 'claude-haiku-4-5-20251001' } else { 'claude-sonnet-5' }
function Write-Envelope([string]$Text) {
    if ($mode -like 'stamped*') { $Text = '[10:52:50] ' + $Text }
    $usage = [ordered]@{}; $usage[$ranModel] = @{ inputTokens = 10; outputTokens = 20; costUSD = 0.01 }
    Write-Output (@{ type = 'result'; is_error = $false; result = $Text; total_cost_usd = 0.01; modelUsage = $usage } | ConvertTo-Json -Depth 5 -Compress)
}
if ($mode -eq 'malformed') { Write-Envelope 'I cannot do that.'; exit 0 }
if ($mode -eq 'preflight') { Write-Envelope 'OK'; exit 0 }
if ($mode -eq 'stamped-preflight') { Write-Envelope 'OK'; exit 0 }
if ($mode -eq 'rawtext') { Write-Output 'plain text, no envelope'; exit 0 }
$report = @"
DT_BUILD_REPORT_VERSION: 3
RUN_ID: fixture-run
chunk_id: fixture-chunk
attempt: 1
VERDICT:
PASS
CHANGED_FILES:
NONE
COMMANDS_AND_RESULTS:
NONE
EVIDENCE_PATHS:
NONE
CONTINUATION_STATE:
NONE
UNRESOLVED_BLOCKERS:
NONE
DISCOVERED_ENHANCEMENTS:
NONE
credential: ghp_abcdefghijklmnopqrstuvwxyz123456
"@
# CONTINUATION_STATE holds exactly one entry, so the trailing free text sits under DISCOVERED_ENHANCEMENTS.
if($env:DT_FAKE_UNICODE_TEXT){
    $report += "`n"+$env:DT_FAKE_UNICODE_TEXT
    [Console]::Error.WriteLine($env:DT_FAKE_UNICODE_TEXT)
}
if ($env:DT_FAKE_CHANGED_REPORT) { $report = [IO.File]::ReadAllText($env:DT_FAKE_CHANGED_REPORT) }
if ($env:DT_FAKE_CHANGE_TREE) {
    [IO.File]::WriteAllText((Join-Path (Get-Location) 'tracked.txt'), 'modified')
    [IO.File]::WriteAllText((Join-Path (Get-Location) 'new space.txt'), 'new')
    Remove-Item -LiteralPath (Join-Path (Get-Location) 'deleted.txt')
    & git add tracked.txt deleted.txt
    if ($env:DT_FAKE_COMMIT_TREE) { & git commit -qm worker }
}
Write-Envelope $report
'@

    if ($Shard -in @(0,2)) {
    # These fake runs fail on purpose, and failure diagnosis then reads the live status page.
    # An empty vendor-status.json in the state folder stops diagnosis before any fetch, so a
    # real vendor incident cannot block the fake Claude lane (it did during Anthropic's
    # 2026-11-16 incident). Removed after the loop; the diagnosis tests stub it themselves.
    $statusStub = Join-Path $routerState 'vendor-status.json'
    Write-Utf8 -Path $statusStub -Content '{}'
    $env:DT_FAKE_SETTINGS_RECEIPT = Join-Path $tempRoot 'chunk-settings-receipt.txt'
    foreach ($failureMode in @('stamped-preflight', 'exit', 'timeout')) {
        $env:DT_FAKE_CLAUDE_MODE = $failureMode
        $failureOutput = Join-Path $tempRoot ('settings-' + $failureMode + '.md')
        # The fake reaches its settings receipt about 4 s after the wrapper starts on SNOWWHITE
        # (measured 2026-11-16), so 3 s timed out first. The timeout fixture sleeps 30 s, so 10 s
        # still exercises the timeout path.
        Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $failureOutput -ClaudeCliPath $fakeClaude -Model 'claude-sonnet-5' -Effort low -SelectionReason 'settings cleanup fixture' -SingleDispatch -TimeoutMs 10000 -Json *> $null
        Assert-True ($LASTEXITCODE -ne 0) "Claude chunk rejects $failureMode"
        Assert-True (Test-Path -LiteralPath $env:DT_FAKE_SETTINGS_RECEIPT) "Claude chunk $failureMode received settings"
        $settingsFile = [IO.File]::ReadAllText($env:DT_FAKE_SETTINGS_RECEIPT)
        Assert-True (-not (Test-Path -LiteralPath $settingsFile)) "Claude chunk $failureMode cleans settings"
        Remove-Item -LiteralPath $env:DT_FAKE_SETTINGS_RECEIPT
    }
    Remove-Item Env:DT_FAKE_SETTINGS_RECEIPT
    Remove-Item -LiteralPath $statusStub -Force
    $claudeOutput = Join-Path $tempRoot 'claude-wrapper-output.md'
    $env:DT_FAKE_CLAUDE_MODE = 'success'
    # FS-112/113: exercise both wrappers with fake CLIs and the suite's fake alert transport.
    $approvalRun = Join-Path $tempRoot 'attempt-approval-run'
    New-Item -ItemType Directory -Path $approvalRun -Force | Out-Null
    $savedReport = Join-Path $tempRoot 'changed-report.md'
    try {
        foreach ($lane in @('codex', 'claude')) {
            $cliArgs = if ($lane -eq 'codex') { @{ CodexCliPath = $fakeCodex } } else { @{ ClaudeCliPath = $fakeClaude; Model = 'claude-sonnet-5' } }
            $invoke = Join-Path $scriptDir "invoke-$lane-chunk.ps1"
            foreach ($approvalCase in @('missing-operation', 'missing-run', 'pending', 'wrong', 'malformed', 'automatic-second', 'approved', 'approved-higher', 'inferred-run', 'different-run')) {
                Write-Utf8 (Join-Path $approvalRun 'approvals.json') '{"awaiting":{"operation":"retry-original"},"approvals":[]}'
                $approvalArgs = @{ Attempt = 3; ApprovalOperation = 'retry-original'; RunFolder = $approvalRun }
                switch ($approvalCase) {
                    'missing-operation' { $approvalArgs.Remove('ApprovalOperation') }
                    'missing-run' { $approvalArgs.Remove('RunFolder') }
                    'wrong' { Write-Utf8 (Join-Path $approvalRun 'approvals.json') '{"awaiting":null,"approvals":[{"operation":"other"}]}' }
                    'malformed' { Write-Utf8 (Join-Path $approvalRun 'approvals.json') '{invalid' }
                    { $_ -in @('approved', 'approved-higher', 'inferred-run', 'different-run') } { Write-Utf8 (Join-Path $approvalRun 'approvals.json') '{"awaiting":null,"approvals":[{"operation":"retry-original","requested_by":"Danny"}]}' }
                }
                $actualAttempt = if ($approvalCase -eq 'automatic-second') { 2 } elseif ($approvalCase -eq 'approved-higher') { 5 } else { 3 }
                $approvalArgs.Attempt = $actualAttempt
                if ($approvalCase -in @('inferred-run', 'different-run')) {
                    $env:DT_JOB_DIR = Join-Path $approvalRun 'jobs/fixture'
                    New-Item -ItemType Directory -Path $env:DT_JOB_DIR -Force | Out-Null
                    if ($approvalCase -eq 'inferred-run') { $approvalArgs.Remove('RunFolder') }
                    else { $approvalArgs.RunFolder = $tempRoot }
                }
                $retryPrompt = Join-Path $tempRoot 'retry-prompt.md'
                Write-Utf8 $retryPrompt "RUN_ID: fixture-run`nchunk_id: fixture-chunk`nattempt: $actualAttempt`nfixture"
                Write-Utf8 $savedReport "DT_BUILD_REPORT_VERSION: 2`nRUN_ID: fixture-run`nchunk_id: fixture-chunk`nattempt: $actualAttempt`nCHANGED_FILES:`nNONE`nCOMMANDS_AND_RESULTS:`nNONE`nUNRESOLVED_BLOCKERS:`nNONE`nDISCOVERED_ENHANCEMENTS:`nNONE"
                $env:DT_FAKE_CHANGED_REPORT = $savedReport
                $out = Join-Path $tempRoot "$lane-approval-$approvalCase.md"
                $log = & pwsh -NoProfile -File $invoke -ProjectPath $workingTree -PromptPath $retryPrompt -OutputPath $out @cliArgs @approvalArgs -Effort low -SelectionReason 'approved retry fixture' -Json 2>&1
                Remove-Item Env:DT_JOB_DIR -ErrorAction SilentlyContinue
                if ($approvalCase -in @('automatic-second', 'approved', 'approved-higher', 'inferred-run')) {
                    Assert-True ($LASTEXITCODE -eq 0) "$lane $approvalCase attempt $actualAttempt succeeds: $($log -join ' ' )"
                    $prov = Get-Content -Raw "$out.provenance.json" | ConvertFrom-Json
                    Assert-True ($prov.attempt -eq $actualAttempt -and $prov.approval_operation -eq 'retry-original') "$lane preserves actual attempt and approval operation"
                } else {
                    Assert-True ($LASTEXITCODE -ne 0 -and ($log -join ' ') -match 'ATTEMPT_APPROVAL_REQUIRED' -and -not (Test-Path $out)) "$lane refuses $approvalCase before dispatch"
                }
            }
            foreach ($case in @('clean', 'false-none', 'match', 'extra', 'committed', 'readonly')) {
                $tree = Join-Path $tempRoot "$lane-changes-$case"
                New-Item -ItemType Directory -Path $tree -Force | Out-Null
                & git -C $tree init -q
                & git -C $tree config user.email fixture@example.invalid
                & git -C $tree config user.name Fixture
                Write-Utf8 (Join-Path $tree 'tracked.txt') 'original'
                Write-Utf8 (Join-Path $tree 'deleted.txt') 'original'
                & git -C $tree add .
                & git -C $tree commit -qm initial
                $start = & git -C $tree rev-parse HEAD
                $env:DT_FAKE_CHANGE_TREE = if ($case -in @('false-none', 'match', 'committed')) { '1' } else { $null }
                $env:DT_FAKE_COMMIT_TREE = if ($case -eq 'committed') { '1' } else { $null }
                $files = if ($case -in @('match', 'committed')) { '- `tracked.txt`' + "`n" + '- `new space.txt`' + "`n" + '- `deleted.txt`' } elseif ($case -in @('extra', 'readonly')) { 'invented.txt' } else { 'NONE' }
                Write-Utf8 $savedReport "DT_BUILD_REPORT_VERSION: 2`nRUN_ID: fixture-run`nchunk_id: fixture-chunk`nattempt: 1`nCHANGED_FILES:`n$files`nCOMMANDS_AND_RESULTS:`nNONE`nUNRESOLVED_BLOCKERS:`nNONE`nDISCOVERED_ENHANCEMENTS:`nNONE"
                $out = Join-Path $tempRoot "$lane-changes-$case.md"
                $modeArgs = if ($case -eq 'readonly') { @{ ReadOnly = $true } } else { @{} }
                $log = & pwsh -NoProfile -File $invoke -ProjectPath $tree -PromptPath $wrapperPrompt -OutputPath $out @cliArgs @modeArgs -Effort low -SelectionReason 'changed files fixture' -Json 2>&1
                Assert-True ($LASTEXITCODE -eq 0) "$lane $case changed-files check does not fail job"
                $prov = Get-Content -Raw "$out.provenance.json" | ConvertFrom-Json
                $expectedCount = if ($env:DT_FAKE_CHANGE_TREE) { 3 } else { 0 }
                Assert-True (@($prov.actual_changed_files).Count -eq $expectedCount) "$lane $case records tracked, deleted, staged and untracked changes"
                $mismatch = $case -in @('false-none', 'extra')
                Assert-True (($prov.warnings -contains 'REPORT_CHANGED_FILES_MISMATCH') -eq $mismatch -and (($log -join ' ') -match 'REPORT_CHANGED_FILES_MISMATCH') -eq $mismatch) "$lane $case warning is recorded and printed only on mismatch"
                Assert-True (($case -eq 'readonly' -and $null -eq $prov.start_commit) -or $prov.start_commit -eq $start) "$lane $case uses the start commit only in write mode"
            }
        }
    } finally {
        Remove-Item Env:DT_FAKE_CHANGED_REPORT, Env:DT_FAKE_CHANGE_TREE, Env:DT_FAKE_COMMIT_TREE -ErrorAction SilentlyContinue
    }
    # Run pins use the existing fake catalog/CLI and restore caller hints after every case.
    foreach ($pinCase in @('match', 'reason', 'vendor', 'model')) {
        $savedPinVendor = $env:DT_BUILD_RUN_PIN_VENDOR; $savedPinModel = $env:DT_BUILD_RUN_PIN_MODEL
        try {
            $env:DT_BUILD_RUN_PIN_VENDOR = if ($pinCase -eq 'vendor') { 'codex' } else { 'claude' }
            $env:DT_BUILD_RUN_PIN_MODEL = 'claude-sonnet-5'
            $pinArgs = @{}
            if ($pinCase -eq 'model') { $pinArgs.Model = 'conflicting-model' }
            if ($pinCase -eq 'reason') { $pinArgs.SelectionReason = 'fixture reason' }
            $pinOutput = Join-Path $tempRoot "claude-run-pin-$pinCase.md"
            $env:DT_FAKE_CLAUDE_MODE = 'success'
            # Keep hashtable splatting at the real CLI boundary: Invoke-TestPwsh
            # intentionally accepts only flat argv, not PowerShell parameter maps.
            & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-claude-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $pinOutput -ClaudeCliPath $fakeClaude -Category routine-coding -Effort medium @pinArgs -Json *> $null
            $pinExit = $LASTEXITCODE
            $pinProv = Get-Content -Raw -LiteralPath "$pinOutput.provenance.json" | ConvertFrom-Json
            if ($pinCase -in @('match', 'reason')) {
                Assert-True ($pinExit -eq 0 -and $pinProv.pass -and $pinProv.actual_model -eq 'claude-sonnet-5' -and $pinProv.resolved_model -eq $fixtureRoster.jobs.coder.backup -and $pinProv.router_reason -eq 'run pin') "claude pin resolves without Model ($pinCase)"
                $wantReason = if ($pinCase -eq 'reason') { 'fixture reason; run pin claude-sonnet-5' } else { 'run pin' }
                Assert-True ($pinProv.selection_reason -eq $wantReason) "claude pin records selection reason ($pinCase)"
            } else {
                $wantCode = if ($pinCase -eq 'vendor') { 'RUN_PIN_VENDOR' } else { 'RUN_PIN_MODEL' }
                Assert-True ($pinExit -ne 0 -and $pinProv.pass -eq $false -and $pinProv.failure_category -eq 'environment' -and $pinProv.termination_reason -match "CLAUDE_INVOKE_FAIL: ${wantCode}:") "claude pin refusal carries failure provenance ($pinCase)"
            }
        } finally { $env:DT_BUILD_RUN_PIN_VENDOR = $savedPinVendor; $env:DT_BUILD_RUN_PIN_MODEL = $savedPinModel }
    }
    $claudeMissingReason = Join-Path $tempRoot 'claude-wrapper-missing-reason.md'
    Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') `
        -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $claudeMissingReason `
        -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Tier standard -Effort medium -Attempt 1 -Json *> $null
    Assert-True ($LASTEXITCODE -ne 0) "Claude wrapper allowed a substantive dispatch without -SelectionReason"
    Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') `
        -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $claudeMissingReason `
        -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Tier standard -Effort medium -SelectionReason "line one`nline two" -Attempt 1 -Json *> $null
    Assert-True ($LASTEXITCODE -ne 0) "Claude wrapper allowed a multiline -SelectionReason"
    Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') `
        -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $claudeOutput `
        -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Tier standard -Effort medium -SelectionReason 'ordinary fixture verification logic' -Attempt 1 -Json *> $null
    Assert-True ($LASTEXITCODE -eq 0) "mock Claude success path failed"
    $hardwarePromptCapture = Join-Path $tempRoot 'claude-adhoc-hardware-prompt.txt'
    $savedPromptCapture = $env:DT_FAKE_UNICODE_PROMPT
    try {
        $env:DT_FAKE_UNICODE_PROMPT = $hardwarePromptCapture
        $hardwareOutput = Join-Path $tempRoot 'claude-adhoc-hardware.md'
        $hardwareObserved = (Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $hardwareOutput -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Category routine-coding -Effort medium -SelectionReason 'hardware worker rule fixture' -AdHoc -MaxFixRounds 5 -Json 2>&1) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0 -and [IO.File]::ReadAllText($hardwarePromptCapture).Contains('pytest-xdist -n <budget>')) "ad-hoc Claude workers receive the shared hardware rule; exit=$LASTEXITCODE; observed=$hardwareObserved"
        Assert-True ([IO.File]::ReadAllText($hardwarePromptCapture).Contains('Allow at most 5 fix rounds')) 'ad-hoc Claude receives custom fix-round budget'
        Assert-True ([IO.File]::ReadAllText($hardwarePromptCapture).Contains('until green') -and [IO.File]::ReadAllText($hardwarePromptCapture).Contains('network/SSH') -and [IO.File]::ReadAllText($hardwarePromptCapture).Contains('git symbolic-ref')) 'ad-hoc Claude receives repair, environment and live facts'
        $hardwareProvenance = Get-Content -Raw "$hardwareOutput.provenance.json" | ConvertFrom-Json
        Assert-True ($hardwareProvenance.prompt_sha256 -eq (Get-FileHash -LiteralPath $wrapperPrompt -Algorithm SHA256).Hash.ToLowerInvariant() -and $hardwareProvenance.dispatched_prompt_sha256 -ne $hardwareProvenance.prompt_sha256) 'Claude provenance distinguishes source and effective hardware prompt hashes'
        foreach ($scrutinyMode in @($false,$true)) {
            & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-claude-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath "$hardwareOutput.read-$scrutinyMode" -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Category routine-coding -Effort medium -SelectionReason 'read-only environment fixture' -AdHoc -ReadOnly -Scrutiny:$scrutinyMode -Json *> $null
            $readPrompt = [IO.File]::ReadAllText($hardwarePromptCapture)
            Assert-True ($LASTEXITCODE -eq 0 -and $readPrompt.Contains('Do not edit or repair files') -and $readPrompt.Contains('network/SSH') -and -not $readPrompt.Contains('until green') -and -not $readPrompt.Contains('fix them together')) "Claude read-only/scrutiny=$scrutinyMode gets verification without repair instructions"
        }
    } finally { $env:DT_FAKE_UNICODE_PROMPT = $savedPromptCapture }
    $claudeV3Prov = Get-Content -Raw -LiteralPath "$claudeOutput.provenance.json" | ConvertFrom-Json
    Assert-True ($null -eq $claudeV3Prov.report_version_warning) 'Claude v3 report carries no version warning'

    $tierOutput = Join-Path $tempRoot 'claude-tier-normalization.md'
    Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $tierOutput -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Category routine-coding -Effort low -Difficulty HARD -DifficultyReason 'interacting constraints' -SelectionReason 'tier fixture' -Json *> $null
    Assert-True ($LASTEXITCODE -eq 0) 'Claude uppercase difficulty accepted'
    $tierProv = Get-Content -Raw -LiteralPath "$tierOutput.provenance.json" | ConvertFrom-Json
    Assert-True ($tierProv.difficulty -ceq 'hard' -and $tierProv.difficulty_reason -eq 'interacting constraints') 'Claude provenance normalizes uppercase difficulty'
    foreach ($invalid in @(@{Category='routine-coding';Difficulty='hard'}, @{Category='invalid-category';Difficulty='standard'})) {
        $badInputLog = Join-Path $tempRoot 'claude-bad-router-input.log'
        & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-claude-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $tierOutput -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Effort low -SelectionReason 'tier fixture' @invalid -Json *> $badInputLog
        Assert-True ($LASTEXITCODE -ne 0 -and (Get-Content -Raw -LiteralPath $badInputLog) -match 'CLAUDE_INVOKE_FAIL:') 'Claude router validation retains invocation failure prefix'
    }

    $claudeRetained = Get-Content -Raw -LiteralPath $claudeOutput
    Assert-True ($claudeRetained -notmatch 'ghp_') "retained Claude chunk output leaked a credential"
    Assert-True ($claudeRetained -match '\[REDACTED-SECRET\]') "retained Claude chunk output was not redacted"
    $claudeProv = Get-Content -Raw -LiteralPath "$claudeOutput.provenance.json" | ConvertFrom-Json
    Assert-True ([string]$claudeProv.selection_reason -eq 'ordinary fixture verification logic') "Claude provenance omitted selection reason"
    Assert-True ($claudeProv.effort -eq 'medium' -and $claudeProv.disclosure_line -match '^MODEL_SELECTION: fixture-chunk -> claude-sonnet-5 \(routine-coding, effort medium\): ordinary fixture verification logic; router: .+$') 'Claude effort provenance and full disclosure'
    $claudeProv.disclosure_line = $claudeProv.disclosure_line.Replace(', effort medium', '') # Preserve the existing legacy disclosure-structure assertion below.
    Assert-True ([string]$claudeProv.disclosure_line -match '^MODEL_SELECTION: fixture-chunk -> claude-sonnet-5 \(routine-coding\): ordinary fixture verification logic; router: .+$') "Claude provenance omitted canonical disclosure line"
    Assert-True ([string]$claudeProv.requested_model -eq 'claude-sonnet-5') "Claude provenance lost the router-requested model"
    Assert-True ([string]$claudeProv.actual_model -eq 'claude-sonnet-5' -and $claudeProv.resolved_model -eq $fixtureRoster.jobs.coder.backup) "Claude provenance separates actual model from router pick"
    Assert-True (@($claudeProv.models_used).Count -eq 1 -and [string]@($claudeProv.models_used)[0].model -eq 'claude-sonnet-5') "Claude provenance omitted models_used"
    Assert-True ((Get-Content -Raw -LiteralPath "$claudeOutput.provenance.json") -match '"models_used":\s*\[') "Claude provenance models_used is not a JSON array"

    # A run whose reported model is outside the requested family, or whose output
    # carries no model report, fails closed with a provenance record.
    foreach ($badMode in @('wrongmodel', 'rawtext')) {
        $env:DT_FAKE_CLAUDE_MODE = $badMode
        $badOut = Join-Path $tempRoot "claude-wrapper-$badMode.md"
        Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') `
            -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $badOut `
            -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Tier standard -Effort medium -SelectionReason 'ordinary fixture verification logic' -Attempt 1 -Json *> $null
        Assert-True ($LASTEXITCODE -ne 0) "Claude wrapper accepted $badMode output"
        $badProv = Get-Content -Raw -LiteralPath "$badOut.provenance.json" | ConvertFrom-Json
        Assert-True (-not [bool]$badProv.pass) "Claude $badMode provenance claimed PASS"
    }
    $env:DT_FAKE_CLAUDE_MODE = 'success'

    # Slim-session contract: no MCP servers, no Agent tool (blocks nested agents),
    # and -ReadOnly drops the file-writing tools for verifier/review chunks.
    $claudeArgsLog = Join-Path $tempRoot 'claude-args.txt'
    $leanOriginalConfig = $env:CLAUDE_CONFIG_DIR
    try {
    $env:CLAUDE_CONFIG_DIR = $tempRoot
    Write-Utf8 (Join-Path $env:CLAUDE_CONFIG_DIR 'CLAUDE.md') "# Worker fixture`n## Rules`nWORKER-STANDING-RULE`n## Memory System`nMEMORY-ONLY"
    Write-Utf8 (Join-Path $workingTree 'CLAUDE.md') '# Worker tree rules: ACTUAL-WORKER-TREE-RULE'
    $env:DT_FAKE_CLAUDE_ARGS = $claudeArgsLog
    $env:DT_FAKE_LEAN_RECEIPT = Join-Path $tempRoot 'worker-lean-env.txt'
    Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') `
        -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath (Join-Path $tempRoot 'claude-args-build.md') `
        -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Tier standard -Effort medium -SelectionReason 'ordinary fixture implementation logic' -Attempt 1 -Json *> $null
    $buildArgs = Get-Content -Raw -LiteralPath $claudeArgsLog
    Assert-True ($buildArgs -match '--strict-mcp-config') "Claude wrapper did not disable MCP servers"
    Assert-True ($buildArgs -match '--tools\|Bash,Read,Edit,Write,Glob,Grep(\||$)') "Claude wrapper build tool list drifted"
    Assert-True ($buildArgs -notmatch 'Agent') "Claude wrapper exposed the Agent tool to a chunk"
    Assert-True ($buildArgs -match '--disable-slash-commands' -and $buildArgs -match '--append-system-prompt-file' -and $buildArgs.Trim().EndsWith('|--')) 'Claude builder receives generated instructions, skills off and option terminator'
    $workerInstructions = Get-Content -Raw -LiteralPath (Join-Path $tempRoot 'claude-args-build.md.instructions.md')
    Assert-True ($workerInstructions.Contains('standing rules') -and $workerInstructions.Contains('Memory System, Routing Map')) 'worker instructions use conservative generator defaults'
    Assert-True ($workerInstructions.Contains('WORKER-STANDING-RULE') -and -not $workerInstructions.Contains('MEMORY-ONLY') -and [IO.File]::ReadAllText($env:DT_FAKE_LEAN_RECEIPT) -eq '1') 'worker gets live canonical rules with automatic CLAUDE.md loading disabled'
    Assert-True ($workerInstructions.Contains('ACTUAL-WORKER-TREE-RULE')) 'worker generation uses ProjectPath instead of the wrapper cwd'
    Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') `
        -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath (Join-Path $tempRoot 'claude-args-verify.md') `
        -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Tier standard -Effort medium -ReadOnly -SelectionReason 'ordinary fixture verification logic' -Attempt 1 -Json *> $null
    $verifyArgs = Get-Content -Raw -LiteralPath $claudeArgsLog
    Assert-True ($verifyArgs -match '--tools\|Bash,Read,Glob,Grep(\||$)') "Claude wrapper -ReadOnly still exposed write tools"
    Assert-True ($verifyArgs -match '--disable-slash-commands' -and $verifyArgs.Trim().EndsWith('|--')) 'read-only reviewer starts lean too'
    $savedFullContext = $env:DT_BUILD_FULL_CONTEXT; $savedDisableMds = $env:CLAUDE_CODE_DISABLE_CLAUDE_MDS
    $savedRulesConfig = $env:CLAUDE_CONFIG_DIR
    $env:DT_FAKE_LEAN_RECEIPT = Join-Path $tempRoot 'worker-lean-env.txt'
    try {
        $env:DT_BUILD_FULL_CONTEXT = '1'; $env:CLAUDE_CODE_DISABLE_CLAUDE_MDS = '1'
        Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath (Join-Path $tempRoot 'claude-full.md') -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Tier standard -Effort medium -ReadOnly -SelectionReason 'full context opt out fixture' -Json *> $null
        $fullArgs = Get-Content -Raw -LiteralPath $claudeArgsLog
        Assert-True ($LASTEXITCODE -eq 0 -and $fullArgs -notmatch '--append-system-prompt-file|--disable-slash-commands' -and $fullArgs -match '--strict-mcp-config' -and $fullArgs -match '--tools\|Bash,Read,Glob,Grep') 'full context opt out preserves MCP, model and read-only tools'
        Assert-True ([IO.File]::ReadAllText($env:DT_FAKE_LEAN_RECEIPT) -eq '') 'full context opt out clears inherited disable-CLAUDE.md setting on child'
        $env:DT_BUILD_FULL_CONTEXT = $null; $env:CLAUDE_CONFIG_DIR = Join-Path $tempRoot 'missing-rule-root'
        Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath (Join-Path $tempRoot 'claude-rules-fallback.md') -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Tier standard -Effort medium -ReadOnly -SelectionReason 'missing rules fallback fixture' -Json *> $null
        $fallbackArgs = Get-Content -Raw -LiteralPath $claudeArgsLog
        Assert-True ($LASTEXITCODE -eq 0 -and $fallbackArgs -notmatch '--append-system-prompt-file|--disable-slash-commands' -and [IO.File]::ReadAllText($env:DT_FAKE_LEAN_RECEIPT) -eq '') 'missing root restores normal loading even under a lean parent'
    } finally {
        $env:DT_BUILD_FULL_CONTEXT = $savedFullContext; $env:CLAUDE_CODE_DISABLE_CLAUDE_MDS = $savedDisableMds
        $env:CLAUDE_CONFIG_DIR = $savedRulesConfig
        Remove-Item Env:DT_FAKE_LEAN_RECEIPT -ErrorAction SilentlyContinue
    }
    $lowClaudeOutput = Join-Path $tempRoot 'claude-effort-low.md'
    $logReceipt = Join-Path $tempRoot 'claude-log-dir.txt'; $env:DT_FAKE_LOG_DIR_RECEIPT = $logReceipt
    $savedJobDir = $env:DT_JOB_DIR; $env:DT_JOB_DIR = Join-Path $tempRoot 'log-run/jobs/j-0042'
    New-Item -ItemType Directory -Path $env:DT_JOB_DIR -Force | Out-Null
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-claude-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $lowClaudeOutput -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Category routine-coding -Effort low -SelectionReason 'effort argument fixture' -Json *> $null
    Assert-True ($LASTEXITCODE -eq 0 -and (Get-Content -Raw -LiteralPath $claudeArgsLog) -match '--model\|claude-sonnet-5\|--effort\|low(\||$)') 'Claude passes explicit low effort beside model to CLI'
    $env:DT_JOB_DIR = $savedJobDir; Remove-Item Env:DT_FAKE_LOG_DIR_RECEIPT
    if (-not $env:DT_JOB_DIR) { Remove-Item Env:DT_JOB_DIR -ErrorAction SilentlyContinue }
    $claudeLogDir = if (Test-Path -LiteralPath $logReceipt) { [IO.File]::ReadAllText($logReceipt) } else { '' }
    Assert-True ($claudeLogDir -eq [IO.Path]::GetFullPath((Join-Path $tempRoot 'log-run/jobs/j-0042/logs')) -and (Test-Path -LiteralPath $claudeLogDir -PathType Container)) "B2 fix 8: Claude builder under dt-job gets DT_BUILD_LOG_DIR in its job folder ($claudeLogDir)"
    $lowClaudeProv = Get-Content -Raw -LiteralPath "$lowClaudeOutput.provenance.json" | ConvertFrom-Json
    Assert-True ($lowClaudeProv.effort -eq 'low' -and $lowClaudeProv.disclosure_line -match 'effort low') 'Claude low effort provenance and disclosure'
    $missingEffortLog = Join-Path $tempRoot 'claude-missing-effort.log'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-claude-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $lowClaudeOutput -ClaudeCliPath $fakeClaude -SelectionReason 'effort argument fixture' -Json *> $missingEffortLog
    Assert-True ($LASTEXITCODE -ne 0 -and (Get-Content -Raw -LiteralPath $missingEffortLog) -match '-Effort' -and @(Get-Content -LiteralPath $missingEffortLog).Count -eq 1) 'Claude missing -Effort fails closed with one line'
    } finally { $env:CLAUDE_CONFIG_DIR = $leanOriginalConfig }

    $env:DT_FAKE_CLAUDE_MODE = 'preflight'
    Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') -ProjectPath $workingTree -OutputPath (Join-Path $tempRoot 'claude-preflight.md') -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Category routine-coding -Preflight -Json *> $null
    Assert-True ($LASTEXITCODE -eq 0) 'Claude preflight works without -Effort'
    $preflightArgs = Get-Content -Raw -LiteralPath $claudeArgsLog
    Assert-True ($preflightArgs -notmatch '--append-system-prompt-file|--disable-slash-commands' -and -not (Test-Path -LiteralPath (Join-Path $tempRoot 'claude-preflight.md.instructions.md'))) 'preflight skips lean rules generation and flags'
    Remove-Item Env:DT_FAKE_CLAUDE_ARGS -ErrorAction SilentlyContinue
    $env:DT_FAKE_CLAUDE_MODE = 'stamped-preflight'
    Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') -ProjectPath $workingTree -OutputPath (Join-Path $tempRoot 'claude-stamped-preflight.md') -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Category routine-coding -Preflight -Json *> $null
    Assert-True ($LASTEXITCODE -ne 0) 'timestamp-prefixed Claude OK fails preflight'
    $env:DT_FAKE_CLAUDE_MODE = 'stamped-report'
    $stampedOutput = Join-Path $tempRoot 'claude-stamped-report.md'
    Invoke-TestPwsh -Script (Join-Path $scriptDir 'invoke-claude-chunk.ps1') -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $stampedOutput -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Category routine-coding -Effort medium -SelectionReason 'stamped report regression' -Json *> $null
    Assert-True ($LASTEXITCODE -ne 0 -and [string]::IsNullOrEmpty([IO.File]::ReadAllText($stampedOutput))) 'timestamp-prefixed Claude structured report fails without retaining a stripped answer'
    $env:DT_FAKE_CLAUDE_MODE = 'success'

    # Peers rely on inherited console defaults, just like installed PS1 shims.
    # Check the actual prompt received, retained final message and stderr on both lanes.
    }
    if ($Shard -in @(0,3)) {
    & (Join-Path $scriptDir 'tests/test-worker-attempt-header.ps1') -FixtureRoot $tempRoot -ProjectPath $workingTree -FakeCodex $fakeCodex -FakeClaude $fakeClaude
    $unicode = [char]0xA7 + ' snow ' + [char]0x96EA + ' emoji ' + [char]::ConvertFromUtf32(0x1F600) + ' Tibetan ' + [char]0x0F56 + [char]0x0F7C + [char]0x0F51 + [char]0x0F0B + ' quote \" backslash \\'
    $unicodePrompt=Join-Path $tempRoot 'unicode-prompt.md'
    $unicodePromptText="RUN_ID: fixture-run`nchunk_id: fixture-chunk`nattempt: 1`n"+$unicode+"`nline two`ttab"
    Write-Utf8 -Path $unicodePrompt -Content $unicodePromptText
    $priorUnicodeText=$env:DT_FAKE_UNICODE_TEXT;$priorUnicodePrompt=$env:DT_FAKE_UNICODE_PROMPT
    $unicodeResults=@()
    try {
        $env:DT_FAKE_UNICODE_TEXT=$unicode
        foreach($lane in @('codex','claude')) {
            $env:DT_FAKE_UNICODE_PROMPT=Join-Path $tempRoot "$lane-unicode-received.txt"
            $out=Join-Path $tempRoot "$lane-unicode-output.md"
            $cliArgs=if($lane -eq 'codex'){@('-CodexCliPath',$fakeCodex)}else{@('-ClaudeCliPath',$fakeClaude,'-Model','claude-sonnet-5')}
            $env:DT_FAKE_CODEX_MODE='success';$env:DT_FAKE_CLAUDE_MODE='success'
            & pwsh -NoProfile -File (Join-Path $scriptDir "invoke-$lane-chunk.ps1") -ProjectPath $workingTree -PromptPath $unicodePrompt -OutputPath $out -Category routine-coding -Effort medium -SelectionReason 'Unicode transport fixture' -Json @cliArgs *> $null
            . (Join-Path $repoRoot 'scripts/worker-session.ps1')
            $expectedPrompt = $unicodePromptText + "`n$(Get-WorkerSessionRule)`n" + "`nWorker output identity: return the structured dt-build report and echo exactly ``attempt: 1`` in its attempt field.`n"
            $check=@{lane=$lane;success=($LASTEXITCODE -eq 0);prompt=((Get-Content -Raw $env:DT_FAKE_UNICODE_PROMPT) -ceq $expectedPrompt);answer=((Get-Content -Raw $out).Contains($unicode));stream=((Get-Content -Raw "$out.stream.log").Contains($unicode))}
            Write-Output "UNICODE: $lane success=$($check.success); prompt=$($check.prompt); answer=$($check.answer); stream=$($check.stream)"
            $unicodeResults+=$check
        }
        foreach($check in $unicodeResults){
            Assert-True $check.success "$($check.lane) Unicode wrapper invocation"
            Assert-True $check.prompt "$($check.lane) exact Unicode prompt received by default PS1 peer"
            Assert-True $check.answer "$($check.lane) exact Unicode final message retained"
            Assert-True $check.stream "$($check.lane) exact Unicode process stream retained"
        }
        # CommandWithArgs must preserve argv boundaries, literal shell syntax and
        # stdout/stderr and a nonzero CLI exit code.
        . (Join-Path $repoRoot 'scripts/invoke-codex-process.ps1')
        $argvPeer=Join-Path $tempRoot 'argv $ literal peer.ps1'
        Write-Utf8 -Path $argvPeer -Content @'
$prompt=[Console]::In.ReadToEnd()
[IO.File]::WriteAllText($env:DT_FAKE_UNICODE_PROMPT,$prompt)
[Console]::WriteLine((ConvertTo-Json -InputObject @($args) -Compress))
[Console]::Error.WriteLine($env:DT_FAKE_UNICODE_TEXT)
exit 7
'@
        $literalArgs=@('space value','quote " value',"single ' quote",$unicode,'literal $(throw "must not execute"); &','--flag')
        $argvResult=Invoke-CodexProcess -CodexPath $argvPeer -Arguments $literalArgs -Prompt $unicodePromptText -WorkingDirectory $workingTree -TimeoutMs 10000
        Assert-True ($argvResult.exit_code -eq 7 -and -not $argvResult.timed_out) 'UTF8 PS1 bootstrap preserves explicit CLI exit code'
        Assert-True ($argvResult.stdout.Trim() -ceq (ConvertTo-Json -InputObject $literalArgs -Compress)) 'UTF8 PS1 bootstrap preserves spaced, quoted, Unicode and literal shell arguments'
        Assert-True ((Get-Content -Raw $env:DT_FAKE_UNICODE_PROMPT) -ceq $unicodePromptText) 'shared Codex process PS1 Unicode prompt exact'
        Assert-True ($argvResult.stderr.Trim() -ceq $unicode) 'shared Codex process PS1 Unicode stderr exact'
        Write-Utf8 -Path $argvPeer -Content "throw 'fixture terminating error'"
        $thrown=Invoke-CodexProcess -CodexPath $argvPeer -Arguments @('--flag') -Prompt '' -WorkingDirectory $workingTree -TimeoutMs 10000
        Assert-True ($thrown.exit_code -eq 1 -and $thrown.stderr.Contains('fixture terminating error')) 'UTF8 PS1 bootstrap preserves terminating script failure'
    } finally {$env:DT_FAKE_UNICODE_TEXT=$priorUnicodeText;$env:DT_FAKE_UNICODE_PROMPT=$priorUnicodePrompt}

    # Pin the wrapper result consumed by the retry rule on both lanes. All
    # diagnosis, clock, sleep, CLI and alert operations use temp-only fixtures.
    $failureCli = Join-Path $tempRoot 'diagnosed-failure-cli.ps1'
    Write-Utf8 -Path $failureCli -Content @'
if ($args -contains '--version') { Write-Output 'fixture-cli'; exit 0 }
if ($args -contains 'debug') { Get-Content -Raw (Join-Path $env:CODEX_HOME 'models_cache.json'); exit 0 }
[void][Console]::In.ReadToEnd()
[Console]::Error.WriteLine('fixture vendor server error')
exit 1
'@
    $dispatchSeams = Join-Path $tempRoot 'diagnosed-failure-seams.ps1'
    Write-Utf8 -Path $dispatchSeams -Content @'
$script:fixtureClock = [datetimeoffset]'2030-01-01T00:00:00Z'
$script:RouterDiagnosisClock = { $script:fixtureClock }
$script:RouterDispatchSleep = { param([int]$Milliseconds) $script:fixtureClock = $script:fixtureClock.AddMilliseconds($Milliseconds) }
$script:RouterDiagnosisDns = { param($ApiHost) $env:DT_BUILD_TEST_VERDICT -ne 'offline' }
$script:RouterDiagnosisHttp = {
    param($Uri)
    if ($Uri -like '*connecttest*') {
        if ($env:DT_BUILD_TEST_VERDICT -eq 'offline') { throw 'fixture offline' }
        return 'connected'
    }
    if ($Uri -like '*unresolved*') { return [pscustomobject]@{ incidents = @([pscustomobject]@{ id = 'fixture-incident'; components = @([pscustomobject]@{ id = 'component' }) }) } }
    $config = Get-Content -Raw (Join-Path $repoRoot 'references/model-router/vendor-status.json') | ConvertFrom-Json
    $lane = if ($Uri -eq $config.codex.components_url) { $config.codex } else { $config.claude }
    return [pscustomobject]@{ components = @($lane.components | ForEach-Object { [pscustomobject]@{ name = $_; id = 'component'; status = $(if ($env:DT_BUILD_TEST_VERDICT -eq 'vendor_incident') { 'partial_outage' } else { 'operational' }) } }) }
}
'@
    $savedDispatchSeams = $env:DT_BUILD_DISPATCH_SEAMS
    $savedTestVerdict = $env:DT_BUILD_TEST_VERDICT
    try {
        $env:DT_BUILD_DISPATCH_SEAMS = $dispatchSeams
        foreach ($lane in @('codex','claude')) {
            foreach ($verdict in @('offline','vendor_incident','unexplained')) {
                Remove-Item (Join-Path $routerState 'vendor-status-cache.json'),(Join-Path $routerState 'vendor-blocks.json') -Force -ErrorAction SilentlyContinue
                $env:DT_BUILD_TEST_VERDICT = $verdict
                $out = Join-Path $tempRoot "$lane-$verdict.md"
                $resultPath = Join-Path $tempRoot "$lane-$verdict.json"
                $errPath = Join-Path $tempRoot "$lane-$verdict.stderr"
                $cliArgs = if ($lane -eq 'codex') { @('-CodexCliPath', $failureCli) } else { @('-ClaudeCliPath', $failureCli) }
                & pwsh -NoProfile -File (Join-Path $scriptDir "invoke-$lane-chunk.ps1") `
                    -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $out `
                    -Category routine-coding -Effort medium -SelectionReason 'diagnosed failure contract fixture' `
                    -Attempt 1 -TimeoutMs 120000 -Json @cliArgs 1>$resultPath 2>$errPath
                Assert-True ($LASTEXITCODE -ne 0) "$lane $verdict fails the piece"
                $result = Get-Content -Raw -LiteralPath $resultPath | ConvertFrom-Json
                $prov = Get-Content -Raw -LiteralPath "$out.provenance.json" | ConvertFrom-Json
                $termination = 'ROUTER_' + $verdict.ToUpperInvariant()
                foreach ($record in @($result, $prov)) {
                    Assert-True ($record.termination_reason -ceq $termination) "$lane $verdict termination_reason contract: $($record.termination_reason)"
                    Assert-True ($record.failure_category -ceq 'environment' -and $record.diagnosis -ceq $verdict) "$lane $verdict environment and diagnosis contract"
                    if ($verdict -eq 'vendor_incident') {
                        $other = if ($lane -eq 'codex') { 'claude' } else { 'codex' }
                        Assert-True ($record.backup_pick.vendor -eq $other -and $record.backup_pick.model -and $record.backup_pick.effort) "$lane incident result carries usable other-vendor backup pick"
                    }
                }
            }
            # B2 fix 5: a preflight that pages (ROUTER_ALERT) keeps -Json stdout one parseable document.
            # This is a fresh delivery fixture, independent of identical probes above.
            Remove-Item (Join-Path $routerState 'vendor-status-cache.json'),(Join-Path $routerState 'vendor-blocks.json'),(Join-Path $routerState 'alert-log.jsonl') -Force -ErrorAction SilentlyContinue
            $env:DT_BUILD_TEST_VERDICT = 'unexplained'
            $out = Join-Path $tempRoot "$lane-preflight-alert.md"
            $resultPath = Join-Path $tempRoot "$lane-preflight-alert.json"
            $errPath = Join-Path $tempRoot "$lane-preflight-alert.stderr"
            $cliArgs = if ($lane -eq 'codex') { @('-CodexCliPath', $failureCli) } else { @('-ClaudeCliPath', $failureCli) }
            & pwsh -NoProfile -File (Join-Path $scriptDir "invoke-$lane-chunk.ps1") -ProjectPath $workingTree -OutputPath $out `
                -Category code-review -Preflight -TimeoutMs 120000 -Json @cliArgs 1>$resultPath 2>$errPath
            $stdoutText = [IO.File]::ReadAllText($resultPath).Trim()
            $stderrText = [IO.File]::ReadAllText($errPath)
            $parsed = $null; try { $parsed = $stdoutText | ConvertFrom-Json -ErrorAction Stop } catch { }
            Assert-True ($stdoutText.StartsWith('{') -and $stdoutText.EndsWith('}') -and $null -ne $parsed -and $parsed.preflight -and -not $stdoutText.Contains('ROUTER_ALERT')) "$lane -Preflight -Json stdout is exactly one JSON document ($($stdoutText.Substring(0, [Math]::Min(160, $stdoutText.Length))))"
            Assert-True ($stderrText.Contains('ROUTER_ALERT:')) "$lane -Preflight -Json pages on stderr"
            # A coordinator that parses stdout this way (python json.loads) must succeed.
            & python -c "import json,sys; json.loads(open(sys.argv[1], encoding='utf-8').read())" $resultPath
            Assert-True ($LASTEXITCODE -eq 0) "$lane -Preflight -Json stdout parses with python json.loads"
        }
    } finally {
        Remove-Item (Join-Path $routerState 'vendor-status-cache.json'),(Join-Path $routerState 'vendor-blocks.json') -Force -ErrorAction SilentlyContinue
        $env:DT_BUILD_DISPATCH_SEAMS = $savedDispatchSeams
        $env:DT_BUILD_TEST_VERDICT = $savedTestVerdict
    }

    # Every assembled prompt carries the standing context-discipline rules and
    # the checkpoint field; removing either silently restores unbounded builders.
    $assembler = Get-Content -Raw -LiteralPath (Join-Path $scriptDir 'assemble-codex-prompt.ps1')
    Assert-True ($assembler -match 'Do not spawn subagents') "assembled prompt lost the nested-agent ban"
    Assert-True ($assembler.Contains('Get-WorkerHardwareRule') -and $assembler.Contains('- $hardwareRule')) 'both assembled worker lanes receive the hardware rule'
    Assert-True ($assembler.Contains('Get-WorkerEnvironmentRule') -and $assembler.Contains('- $environmentRule')) 'both assembled worker lanes receive environment and live-fact rules'
    Assert-True ($assembler -match 'after about 100 tool calls') "assembled prompt lost the checkpoint rule"
    Assert-True ($assembler -match '(?m)^CONTINUATION_STATE:') "assembled report lost the CONTINUATION_STATE field"

    # Usage collector: an executed acceptance gate marks an orchestrator, a session
    # that only mentions the script does not, nested agents and unset models are
    # flagged, and a broken environment never fails the build.
    $usageHome = Join-Path $tempRoot 'usage-claude-home'
    $usageProject = Join-Path $usageHome 'projects/fixture-project'
    New-Item -ItemType Directory -Path (Join-Path $usageProject 'sess-orch/subagents') -Force | Out-Null
    $usageLine = {
        param($id, $block, $cacheRead)
        (@{ type = 'assistant'; timestamp = '2030-01-01T00:00:00Z'; message = @{ id = $id; model = 'claude-opus-5'
            usage = @{ input_tokens = 10; cache_creation_input_tokens = 0; cache_read_input_tokens = $cacheRead; output_tokens = 5 }
            content = @($block) } } | ConvertTo-Json -Depth 8 -Compress)
    }
    $gateCall = @{ type = 'tool_use'; name = 'Bash'; input = @{ command = 'pwsh -File scripts/verify-milestone-acceptance.ps1 -RoadmapPath r.md -MilestoneId M01 -WorkingTree .dt-build/fixture-usage-run' } }
    $mention = @{ type = 'tool_use'; name = 'Bash'; input = @{ command = 'echo "verify-milestone-acceptance.ps1", "write-build-state.ps1"' } }
    $spawn = @{ type = 'tool_use'; name = 'Agent'; input = @{ prompt = 'look around' } }
    Write-Utf8 -Path (Join-Path $usageProject 'sess-orch.jsonl') -Content (& $usageLine 'm1' $gateCall 400000)
    Write-Utf8 -Path (Join-Path $usageProject 'sess-orch/subagents/agent-builder.jsonl') -Content (& $usageLine 'm2' $spawn 1000)
    Write-Utf8 -Path (Join-Path $usageProject 'sess-mention.jsonl') -Content (& $usageLine 'm3' $mention 1000)
    $usageOut = Join-Path $tempRoot 'usage-out'
    $savedClaudeHome = $env:CLAUDE_CONFIG_DIR; $savedUsageCache = $env:DT_BUILD_USAGE_CACHE; $savedCodexHome = $env:CODEX_HOME
    try {
        $env:CLAUDE_CONFIG_DIR = $usageHome
        $env:DT_BUILD_USAGE_CACHE = Join-Path $tempRoot 'usage-cache'
        $env:CODEX_HOME = Join-Path $tempRoot 'usage-no-codex'
        $usageStdout = (& pwsh -NoProfile -File (Join-Path $scriptDir 'collect-usage.ps1') -OutDir $usageOut -Baseline '2029-01-01') -join "`n"
        Assert-True ($LASTEXITCODE -eq 0) "usage collector returned nonzero"
        $usageRows = @(Get-ChildItem -LiteralPath $usageOut -Filter 'usage-ledger-*.jsonl' | Get-Content | ForEach-Object { $_ | ConvertFrom-Json })
        Assert-True ($usageRows.Count -eq 1) "usage collector should keep only the session that executed a dt-build gate"
        Assert-True ([string]$usageRows[0].run_id -eq 'fixture-usage-run') "usage collector lost the run id"
        Assert-True ([int]$usageRows[0].nested_agents -eq 1) "usage collector missed a nested agent"
        Assert-True ($usageStdout -match 'DT_BUILD_USAGE_ALERT: fixture-usage-run .*context peaked at 400K; 1 nested agents') "usage collector did not alert on a new flagged run"
        Assert-True (Test-Path -LiteralPath (Join-Path $usageOut 'usage-dashboard.html')) "usage dashboard was not rendered"
        $usageAgain = (& pwsh -NoProfile -File (Join-Path $scriptDir 'collect-usage.ps1') -OutDir $usageOut -Baseline '2029-01-01') -join "`n"
        Assert-True ($usageAgain -notmatch 'DT_BUILD_USAGE_ALERT') "usage collector re-alerted on an already-seen flag"
    }
    finally {
        $env:CLAUDE_CONFIG_DIR = $savedClaudeHome; $env:DT_BUILD_USAGE_CACHE = $savedUsageCache; $env:CODEX_HOME = $savedCodexHome
    }

    $env:DT_FAKE_CLAUDE_MODE = 'malformed'
    $claudeMalformed = Join-Path $tempRoot 'claude-wrapper-malformed.md'
    & pwsh -NoProfile -File (Join-Path $scriptDir 'invoke-claude-chunk.ps1') `
        -ProjectPath $workingTree -PromptPath $wrapperPrompt -OutputPath $claudeMalformed `
        -ClaudeCliPath $fakeClaude -Model claude-sonnet-5 -Tier standard -Effort medium -SelectionReason 'ordinary fixture verification logic' -Attempt 1 -Json *> $null
    Assert-True ($LASTEXITCODE -ne 0) "malformed Claude output was accepted"
    $claudeMalformedProv = Get-Content -Raw -LiteralPath "$claudeMalformed.provenance.json" | ConvertFrom-Json
    Assert-True (-not [bool]$claudeMalformedProv.pass) "malformed Claude-output failure provenance claimed PASS"
    Remove-Item Env:DT_FAKE_CLAUDE_MODE -ErrorAction SilentlyContinue

    # FS-59: both real wrappers disclose their choice while fixture CLI is held.
    foreach ($lane in @('codex','claude')) {
        $selectionRun = Join-Path $tempRoot "selection-$lane"
        New-Item -ItemType Directory -Path $selectionRun -Force | Out-Null
        $releaseSelection = Join-Path $selectionRun 'release'
        $env:DT_FAKE_SELECTION_RELEASE = $releaseSelection
        $env:DT_FAKE_CODEX_MODE = 'success'; $env:DT_FAKE_CLAUDE_MODE = 'success'
        $cli = if ($lane -eq 'codex') { $fakeCodex } else { $fakeClaude }
        $model = if ($lane -eq 'codex') { 'gpt-6.1-sol' } else { 'claude-sonnet-5' }
        $launcher = Join-Path $selectionRun 'launch.ps1'
        $selectionReport = Join-Path $selectionRun 'report.md'
        $wrapper = Join-Path $scriptDir "invoke-$lane-chunk.ps1"
        Write-Utf8 $launcher "& '$wrapper' -ProjectPath '$workingTree' -PromptPath '$wrapperPrompt' -OutputPath '$selectionReport' -$($lane)CliPath '$cli' -Model '$model' -Category routine-coding -SelectionReason 'held selection fixture' -Effort medium -Json; exit `$LASTEXITCODE"
        $dtJobScript = Join-Path $scriptDir 'dt-job.ps1'
        try {
            $startRaw = & pwsh -NoProfile -File $dtJobScript start -RunFolder $selectionRun -Kind worker -ScriptPath $launcher -Json
            Assert-True ($LASTEXITCODE -eq 0) "$lane selection fixture starts"
            $startJob = ($startRaw -join "`n") | ConvertFrom-Json
            $deadline = [DateTime]::UtcNow.AddSeconds(30)
            do {
                Start-Sleep -Milliseconds 200
                $statusRaw = & pwsh -NoProfile -File $dtJobScript status -RunFolder $selectionRun -JobId $startJob.job_id -Json
                $liveStatus = ($statusRaw -join "`n") | ConvertFrom-Json
            } while (($null -eq $liveStatus.model_selection -or -not (Test-Path -LiteralPath "$selectionReport.provenance.json")) -and [DateTime]::UtcNow -lt $deadline)
            Assert-True (Test-Path -LiteralPath "$selectionReport.provenance.json") "$lane running job has started provenance"
            $startedProvenance = Get-Content -Raw -LiteralPath "$selectionReport.provenance.json" | ConvertFrom-Json
            Assert-True ($liveStatus.status -eq 'running' -and $liveStatus.model_selection.model -eq $model -and $liveStatus.model_selection.disclosure_line -match '^MODEL_SELECTION:' -and $null -eq $startedProvenance.finished_utc -and $null -eq $startedProvenance.execution_result -and $null -eq $startedProvenance.independent_acceptance) "$lane running job exposes selection before completion"
            $expectedRouterModel=if($lane -eq 'codex'){$fixtureRoster.jobs.coder.first}else{$fixtureRoster.jobs.coder.backup}
            Assert-True ($startedProvenance.lane -eq $lane -and $startedProvenance.resolved_model -eq $expectedRouterModel -and $startedProvenance.requested_model -eq $model) "$lane started override preserves router pick, request and lane"
            $allRaw = & pwsh -NoProfile -File $dtJobScript status -RunFolder $selectionRun -Json
            $allStatus = ($allRaw -join "`n") | ConvertFrom-Json
            Assert-True ($allStatus.jobs[0].model_selection.vendor -eq $lane) "$lane run status exposes running selection"
        } finally {
            Write-Utf8 $releaseSelection 'release'
            Remove-Item Env:DT_FAKE_SELECTION_RELEASE -ErrorAction SilentlyContinue
        }
        $waitRaw = & pwsh -NoProfile -File $dtJobScript wait -RunFolder $selectionRun -JobId $startJob.job_id -All -TimeoutSec 30 -Json
        Assert-True ($LASTEXITCODE -eq 0) "$lane selection fixture finishes; exit=$LASTEXITCODE; observed=$($waitRaw -join ' ')"
    }

    }
    Write-Output 'PASS: dt-build regression suite'
    Write-Output "SUMMARY: $script:passed passed"
}
catch {
    [Console]::Error.WriteLine("Regression failure artifacts: $tempRoot")
    $tempRoot = '' # Retain the fixture tree for diagnosis.
    throw
}
finally {
    $env:DT_BUILD_STATE_DIR = $originalBuildStateDir
    $env:DT_ROUTER_TEST_FAKE_CLI_ROOT = $originalFakeCliRoot
    $env:DT_BUILD_LEAN_BOOTSTRAP = $originalLeanBootstrap
    $env:DT_JOB_ID = $originalJobId
    $env:DT_JOB_DIR = $originalJobDir
    $env:DT_BUILD_COORDINATOR_ID = $originalCoordinatorId
    if ($null -eq $originalCodexHome) { Remove-Item Env:CODEX_HOME -ErrorAction SilentlyContinue }
    else { $env:CODEX_HOME = $originalCodexHome }
    $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS = $originalClaudeCredentials
    $env:DT_MODEL_ROUTER_STATE = $originalRouterState
    $env:DT_MODEL_ROUTER_ALERT_TRANSPORT = $originalAlertTransport
    $env:DT_BUILD_HEADLESS = $originalHeadless
    Remove-Item Env:DT_FAKE_CODEX_MODE -ErrorAction SilentlyContinue
    if ($tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

exit 0
