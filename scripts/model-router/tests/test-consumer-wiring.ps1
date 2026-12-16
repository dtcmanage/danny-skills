Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# This harness exercises standalone wrappers; do not inherit a managed job's record paths.
Remove-Item Env:DT_JOB_ID, Env:DT_JOB_DIR, Env:DT_BUILD_COORDINATOR_ID -ErrorAction SilentlyContinue

$script:passed = 0
function Assert-True([bool]$Condition, [string]$Name) {
    if (-not $Condition) { throw "FAIL: $Name" }
    $script:passed++
    Write-Output "PASS: $Name"
}
function Write-Utf8([string]$Path, [string]$Content) {
    $parent = Split-Path -Parent $Path
    if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
}

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..'))
$buildScripts = Join-Path $repoRoot 'skills/dt-build/scripts'
$fixtureReset = [datetimeoffset]::Now.AddDays(1)
$fixtureResetUtc = $fixtureReset.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
$fixtureResetEt = $fixtureReset.ToString("yyyy-MM-dd'T'HH:mm:sszzz")
$fixtureResetEpoch = $fixtureReset.ToUnixTimeSeconds()
$saved = @{}
foreach ($name in @('DT_MODEL_ROUTER_STATE','DT_MODEL_ROUTER_ALERT_TRANSPORT','DT_MODEL_ROUTER_CODEX_SESSIONS','CODEX_HOME','DT_FAKE_CLAUDE_MODE','DT_FAKE_CODEX_MODE','DT_BUILD_DISPATCH_SEAMS','DT_FAKE_DIAGNOSIS','DT_FAKE_DISPATCH_COUNTER')) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
$temp = Join-Path ([IO.Path]::GetTempPath()) ('model-router-wiring-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temp | Out-Null
$priorClaudeCredentials = $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS
$env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS = Join-Path $temp 'missing-claude-credentials.json'

try {
    # Isolation: temp router state, fresh catalog-check stamp (no network), a fake alert
    # transport for child processes (no real alert can be sent), and an approved fixture roster.
    $state = Join-Path $temp 'state'
    New-Item -ItemType Directory -Path $state | Out-Null
    $env:DT_MODEL_ROUTER_STATE = $state
    # Hermetic Claude CLI model list: the resolver otherwise reads the installed binary.
    $env:DT_ROUTER_CLAUDE_SHIPPED_MODELS = 'claude-haiku-4-5-20251001,claude-haiku-5-5,claude-opus-5-5,claude-sonnet-5,claude-fable-5-1'
    $env:DT_MODEL_ROUTER_CODEX_SESSIONS = Join-Path $temp 'empty-sessions'
    New-Item -ItemType Directory -Path $env:DT_MODEL_ROUTER_CODEX_SESSIONS | Out-Null
    Write-Utf8 (Join-Path $state 'last-check.json') (@{ checked_at = (Get-Date).ToString('o') } | ConvertTo-Json)
    $transportLog = Join-Path $temp 'transport.log'
    $fakeTransport = Join-Path $temp 'fake-transport.ps1'
    Write-Utf8 $fakeTransport @"
param(`$request)
Add-Content -LiteralPath '$transportLog' -Value ([string]`$request['kind'] + ' ' + [string]`$request['uri'])
if (`$request['kind'] -eq 'secret') { return 'fake-secret' }
if ([string]`$request['uri'] -like '*/oauth2/applications/@me') { return [pscustomobject]@{ owner = [pscustomobject]@{ id = '1' } } }
if ([string]`$request['uri'] -like '*/users/@me/channels') { return [pscustomobject]@{ id = 'dm' } }
return [pscustomobject]@{ id = 'fake-message' }
"@
    $env:DT_MODEL_ROUTER_ALERT_TRANSPORT = $fakeTransport
    $seams = Join-Path $temp 'dispatch-seams.ps1'
    Write-Utf8 $seams @'
$script:fixtureTime = [datetimeoffset]'2026-10-01T14:00:00Z'
$script:fixtureSleeps = 0
$script:RouterDiagnosisClock = { $script:fixtureTime }
$script:RouterDispatchSleep = {
    param($Milliseconds)
    $script:fixtureTime = $script:fixtureTime.AddMilliseconds($Milliseconds); $script:fixtureSleeps++
    [IO.File]::AppendAllText(($env:DT_FAKE_DISPATCH_COUNTER + '.sleeps'), "$Milliseconds`n")
}
$script:RouterDiagnosisDns = { param($ApiHost) $env:DT_FAKE_DIAGNOSIS -notlike 'offline*' -or ($env:DT_FAKE_DIAGNOSIS -in @('offline-resume','offline-incident') -and $script:fixtureSleeps -ge 6) }
$script:RouterDiagnosisHttp = {
    param($Uri)
    if ($Uri -like '*connecttest*') {
        if ($env:DT_FAKE_DIAGNOSIS -like 'offline*' -and -not ($env:DT_FAKE_DIAGNOSIS -in @('offline-resume','offline-incident') -and $script:fixtureSleeps -ge 6)) { throw 'fixture offline' }
        return 'connected'
    }
    if ($Uri -like '*unresolved*') { return [pscustomobject]@{ incidents=@([pscustomobject]@{ id='fixture-incident'; components=@([pscustomobject]@{ id='component' }) }) } }
    $config = Get-Content -Raw (Join-Path $repoRoot 'references/model-router/vendor-status.json') | ConvertFrom-Json
    $lane = if ($Uri -eq $config.codex.components_url) { $config.codex } else { $config.claude }
    return [pscustomobject]@{ components=@($lane.components | ForEach-Object { [pscustomobject]@{ name=$_; id='component'; status=$(if ($env:DT_FAKE_DIAGNOSIS -in @('incident','offline-incident')) { 'partial_outage' } else { 'operational' }) } }) }
}
'@
    $env:DT_BUILD_DISPATCH_SEAMS = $seams
    function Get-TransportCount { if (Test-Path -LiteralPath $transportLog) { @(Get-Content -LiteralPath $transportLog).Count } else { 0 } }

    $rosterPath = Join-Path $state 'roster.json'
    $roster = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'references/model-router/default-roster.json') | ConvertFrom-Json -Depth 20
    $roster.approved = $true
    $roster.approved_at = '2026-09-28T00:00:00Z'
    Write-Utf8 $rosterPath ($roster | ConvertTo-Json -Depth 20)

    $levels = '"supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"}]'
    $codexHome = Join-Path $temp 'codex-home'
    $catalogJson = '{"fetched_at":"fixture","models":[' +
        '{"slug":"gpt-6-astra","visibility":"list","priority":1,"upgrade":null,"description":"Frontier intelligence.",' + $levels + '},' +
        '{"slug":"gpt-6.1-sol","visibility":"list","priority":2,"upgrade":null,' + $levels + '},' +
        '{"slug":"gpt-6-luna","visibility":"list","priority":3,"upgrade":null,' + $levels + '},' +
        '{"slug":"gpt-5.6-sol","visibility":"list","priority":4,"upgrade":null,' + $levels + '},' +
        '{"slug":"gpt-6-codex-spark","visibility":"list","priority":0,"upgrade":null,' + $levels + '}]}'
    Write-Utf8 (Join-Path $codexHome 'models_cache.json') $catalogJson
    Write-Utf8 (Join-Path $codexHome 'auth.json') '{"auth_mode":"fixture"}'
    $env:CODEX_HOME = $codexHome
    $cachePath = Join-Path $codexHome 'models_cache.json'

    # 1. Resolve-CodexModel delegates to the router; -Tier-only callers map as specified.
    . (Join-Path $repoRoot 'scripts/resolve-codex-model.ps1')
    . (Join-Path $repoRoot 'scripts/model-router/resolve-model.ps1')
    $map = @{ complex = 'complex-coding:True'; standard = 'routine-coding:False'; light = 'mechanical:False' }
    foreach ($tier in $map.Keys) { $m = ConvertTo-RouterCategoryFromTier -Tier $tier; Assert-True ("$($m.category):$($m.protected)" -eq $map[$tier]) "tier $tier maps to $($map[$tier])" }
    Assert-True ((Resolve-CodexModel -Tier complex -CachePath $cachePath -Strict) -eq 'gpt-6.1-sol') 'tier complex resolves complex-coding protected (strongest eligible)'
    Assert-True ((Resolve-CodexModel -Tier standard -CachePath $cachePath -Strict) -eq 'gpt-6.1-sol') 'tier standard resolves routine-coding through the approved roster'
    Assert-True ((Resolve-CodexModel -Tier light -CachePath $cachePath -Strict) -eq 'gpt-6-luna') 'tier light resolves mechanical through the approved roster'
    Assert-True ((Resolve-CodexModel -Category planning -CachePath $cachePath -Strict) -eq 'gpt-6.1-sol') 'category planning resolves through the approved roster'
    Assert-True ((Resolve-CodexModel -Category planning -Protected -CachePath $cachePath -Strict) -eq 'gpt-6.1-sol') 'category planning -Protected keeps the roster member'
    Assert-True ((Resolve-CodexModel -Category ui-frontend -CachePath $cachePath -Strict) -eq 'gpt-6.1-sol') 'category ui-frontend resolves through the router'
    Assert-True ((Resolve-CodexModel -Tier standard -PreferredModel 'gpt-6-astra' -CachePath $cachePath -Strict 3>$null) -eq 'gpt-6-astra') '-PreferredModel override honored'
    $threw = ''; try { [void](Resolve-CodexModel -Tier standard -PreferredModel 'gone-model' -CachePath $cachePath -Strict) } catch { $threw = $_.Exception.Message }
    Assert-True ($threw -match 'not selectable') '-PreferredModel still selectable-checked under -Strict'
    $narrow = Join-Path $temp 'narrow-catalog.json'
    Write-Utf8 $narrow ('{"models":[{"slug":"gpt-5.6-sol","visibility":"list","priority":1,"upgrade":null,' + $levels + '}]}')
    $threw = ''; try { [void](Resolve-CodexModel -Tier standard -CachePath $narrow -Strict) } catch { $threw = $_.Exception.Message }
    Assert-True ($threw -match 'not selectable') 'router pick the catalog cannot select fails closed under -Strict'
    $resolverText = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'scripts/resolve-codex-model.ps1')
    $body = [regex]::Match($resolverText, '(?s)function Resolve-CodexModel \{.*?\n\}').Value
    Assert-True ($body -match 'Resolve-RouterModel' -and $body -notmatch '\$ladder\[') 'Resolve-CodexModel has no generation-ranking pick'

    $expected = @(
        @('routine-coding','gpt-6.1-sol','claude-opus-5-5','medium'),
        @('complex-coding','gpt-6.1-sol','claude-opus-5-5','medium'),
        @('ui-frontend','gpt-6.1-sol','claude-opus-5-5','medium'),
        @('mechanical','gpt-6-luna','claude-haiku-5-5','low'),
        @('code-review','gpt-6.1-sol','claude-opus-5-5','medium'),
        @('planning','gpt-6.1-sol','claude-opus-5-5','medium'),
        @('deep-research','gpt-6.1-sol','claude-opus-5-5','medium'),
        @('math','gpt-6.1-sol','claude-opus-5-5','medium'),
        @('analysis','gpt-6.1-sol','claude-opus-5-5','medium'),
        @('long-form-writing','gpt-6.1-sol','claude-opus-5-5','medium'))
    foreach ($case in $expected) {
        foreach ($lane in @('codex','claude')) {
            $pick = Resolve-RouterModel -Category $case[0] -Lane $lane -SkipModelCheck
            $want = if ($lane -eq 'codex') { $case[1] } else { $case[2] }
            Assert-True ($pick.model -eq $want -and $pick.effort -eq $case[3] -and $pick.roster_source -eq 'state') "approved roster model and effort $($case[0])/$lane"
        }
    }
    $approvedRoster = Get-Content -LiteralPath $rosterPath -Raw
    Remove-Item -LiteralPath $rosterPath
    $fallbackPick = Resolve-RouterModel -Category routine-coding -Lane claude -SkipModelCheck
    Assert-True ($fallbackPick.model -eq 'claude-opus-5-5' -and $fallbackPick.effort -eq 'medium' -and $fallbackPick.roster_source -eq 'default' -and $fallbackPick.alerts -contains 'router-roster-missing') 'missing roster falls back to default with its alert'
    Write-Utf8 $rosterPath $approvedRoster

    # 2. Codex chunk wrapper: router pick, disclosure, provenance, escalation, override.
    $project = Join-Path $temp 'project'
    New-Item -ItemType Directory -Path $project | Out-Null
    & git -C $project init -q
    $prompt = Join-Path $temp 'prompt.md'
    Write-Utf8 $prompt "RUN_ID: wiring-run`nchunk_id: wiring-chunk`nattempt: 1`nfixture"
    $report = "DT_BUILD_REPORT_VERSION: 2`nRUN_ID: wiring-run`nchunk_id: wiring-chunk`nattempt: 1`nCHANGED_FILES:`nNONE`nCOMMANDS_AND_RESULTS:`nNONE`nUNRESOLVED_BLOCKERS:`nNONE`nDISCOVERED_ENHANCEMENTS:`nNONE"
    $fakeCodex = Join-Path $temp 'fake-codex.ps1'
    $launchLog = Join-Path $temp 'model-launches.log'
    Write-Utf8 $fakeCodex @"
if (`$args -contains '--version') { Write-Output 'codex-cli fixture'; exit 0 }
if (`$args -contains 'debug') { Get-Content -Raw -LiteralPath (Join-Path `$env:CODEX_HOME 'models_cache.json'); exit 0 }
[IO.File]::AppendAllText('$launchLog', "codex`n")
[IO.File]::WriteAllText('$launchLog.args.json', (ConvertTo-Json -InputObject @(`$args)))
if (`$env:DT_FAKE_DISPATCH_COUNTER) {
    `$n = if (Test-Path `$env:DT_FAKE_DISPATCH_COUNTER) { [int](Get-Content `$env:DT_FAKE_DISPATCH_COUNTER) } else { 0 }
    `$n++; [IO.File]::WriteAllText(`$env:DT_FAKE_DISPATCH_COUNTER, [string]`$n)
    `$inputText = [Console]::In.ReadToEnd()
    [IO.File]::AppendAllText((`$env:DT_FAKE_DISPATCH_COUNTER + '.calls'), ((@{ args=`$args; prompt=`$inputText } | ConvertTo-Json -Compress) + "`n"))
    if (`$n -eq 1 -or `$env:DT_FAKE_DIAGNOSIS -in @('unexplained-fail','offline-timeout','incident')) { [Console]::Error.WriteLine('fixture vendor failure'); exit 1 }
}
if (`$env:DT_FAKE_CODEX_MODE -eq 'limit') { [Console]::Error.WriteLine('ERROR: usage limit reached; try again at $fixtureResetUtc'); exit 1 }
if (`$env:DT_FAKE_CODEX_MODE -eq 'source-text') { [Console]::Error.WriteLine('Failed to compile rate_limits/usage_limit.ps1: rate limiting middleware'); exit 1 }
if (`$env:DT_FAKE_CODEX_MODE -eq 'too-large') {
    # Real Codex echoes the prompt before the error; the echoed copy quotes the error too and must not count.
    [Console]::Error.WriteLine('quoted: "input_error_code":"input_too_large","max_chars":1,"actual_chars":2')
    [Console]::Error.WriteLine('Error: turn/start: turn/start failed: Input exceeds the maximum length of 1048576 characters. (code -32602), data: {"input_error_code":"input_too_large","max_chars":1048576,"actual_chars":1596376}'); exit 1
}
if (`$env:DT_FAKE_CODEX_MODE -eq 'too-large-echo') {
    [Console]::Error.WriteLine('quoted: "input_error_code":"input_too_large","max_chars":1,"actual_chars":2')
    [Console]::Error.WriteLine('fixture vendor failure'); exit 1
}
if (`$env:DT_FAKE_DIAGNOSIS -eq 'unexplained-invalid') {
    `$idx = [Array]::IndexOf([object[]]`$args, '--output-last-message')
    [IO.File]::WriteAllText([string]`$args[`$idx + 1], 'invalid report'); exit 0
}
if (`$env:DT_FAKE_CODEX_MODE -eq 'touch-project') {
    `$cdIndex = [Array]::IndexOf([object[]]`$args, '--cd')
    [IO.File]::WriteAllText((Join-Path ([string]`$args[`$cdIndex + 1]) 'reviewer-wrote-this.txt'), 'x')
}
`$outIndex = [Array]::IndexOf([object[]]`$args, '--output-last-message')
`$stdin = [Console]::In.ReadToEnd()
if (`$stdin -like '*single word OK*') { [IO.File]::WriteAllText([string]`$args[`$outIndex + 1], 'OK'); exit 0 }
[IO.File]::WriteAllText([string]`$args[`$outIndex + 1], @'
$report
'@)
if (`$args -contains '--json') {
    '{"type":"thread.started","thread_id":"wiring-fixture"}'
    '{"type":"turn.started"}'
    if (`$env:DT_FAKE_CODEX_MODE -eq 'touch-project') {
        '{"type":"item.completed","item":{"id":"write","type":"file_change","status":"completed","changes":[{"path":"reviewer-wrote-this.txt","kind":"add"}]}}'
    }
    '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}'
}
"@
    function Get-WrapperEffort([string[]]$Extra) {
        $categoryIndex = [Array]::IndexOf($Extra, '-Category')
        $tierIndex = [Array]::IndexOf($Extra, '-Tier')
        $category = if ($categoryIndex -ge 0) { $Extra[$categoryIndex + 1] } elseif ($tierIndex -ge 0) { (ConvertTo-RouterCategoryFromTier -Tier $Extra[$tierIndex + 1]).category } else { 'routine-coding' }
        $job = Get-RouterCategoryJob -Category $category
        # Wait-path image dispatches have no model effort; supply an explicit fixture value so the router wait is tested.
        if ($job -eq 'illustrator') { return 'low' }
        $difficulty = 'standard'
        for ($i = 0; $i -lt $Extra.Count - 1; $i++) { if ($Extra[$i] -eq '-Difficulty') { $difficulty = $Extra[$i + 1] } }
        if ($Extra -contains '-RetryAtHardFrom') { $difficulty = 'hard' }
        return [string](Get-RouterTierEffort $roster.jobs.$job first $difficulty)
    }
    function Invoke-CodexWrapper([string]$Name, [string[]]$Extra, [switch]$OmitEffort) {
        $out = Join-Path $temp "$Name.md"
        $effortArgs = if ($OmitEffort) { @() } else { @('-Effort', (Get-WrapperEffort $Extra)) }
        $log = Join-Path $temp "$Name.log"
        $errPath = Join-Path $temp "$Name.stderr.txt"
        & pwsh -NoProfile -File (Join-Path $buildScripts 'invoke-codex-chunk.ps1') -ProjectPath $project -PromptPath $prompt -OutputPath $out -CodexCliPath $fakeCodex -SelectionReason 'fixture reason' -Attempt 1 -Json @effortArgs @Extra >$log 2>$errPath
        $code = $LASTEXITCODE
        $prov = if (Test-Path -LiteralPath "$out.provenance.json") { Get-Content -Raw -LiteralPath "$out.provenance.json" | ConvertFrom-Json } else { $null }
        return [pscustomobject]@{ exit = $code; prov = $prov; stdout = (Get-Content -Raw $log); stderr = (Get-Content -Raw $errPath) }
    }
    $missingEffort = Invoke-CodexWrapper 'codex-missing-effort' @('-Category','routine-coding') -OmitEffort
    Assert-True ($missingEffort.exit -ne 0 -and -not (Test-Path -LiteralPath (Join-Path $temp 'codex-missing-effort.md'))) 'Codex substantive wrapper without -Effort fails closed'
    $hard = Invoke-CodexWrapper 'codex-hard' @('-Category','routine-coding','-Difficulty','hard','-DifficultyReason','Interacting constraints')
    Assert-True ($hard.exit -eq 0 -and $hard.prov.difficulty -eq 'hard' -and $hard.prov.difficulty_reason -eq 'Interacting constraints' -and $hard.prov.effort -eq 'high') 'Codex hard resolves and persists difficulty and reason'
    $retry = Invoke-CodexWrapper 'codex-hard-retry' @('-Category','routine-coding','-RetryAtHardFrom','gpt-6-luna','-DifficultyReason','Standard attempt failed')
    Assert-True ($retry.exit -eq 0 -and $retry.prov.resolved_model -eq 'gpt-6-luna' -and $retry.prov.difficulty -eq 'hard' -and $retry.prov.retry_at_hard_from -eq 'gpt-6-luna') 'Codex hard retry keeps failed model'
    $bad = Invoke-CodexWrapper 'codex-hard-no-reason' @('-Category','routine-coding','-Difficulty','hard')
    Assert-True ($bad.exit -ne 0 -and $bad.stderr -match 'DIFFICULTY_REASON_REQUIRED') 'Codex hard without reason refused'
    $r = Invoke-CodexWrapper 'codex-standard' @('-Tier','standard')
    Assert-True ($r.exit -eq 0 -and $r.prov.resolved_model -eq 'gpt-6.1-sol') 'codex wrapper -Tier standard resolves through the router'
    Assert-True ($r.prov.category -eq 'routine-coding' -and $r.prov.protected -eq $false -and $null -eq $r.prov.escalated_from) 'codex provenance carries category, protected, escalated_from'
    Assert-True ($r.prov.router_reason -and $null -eq $r.prov.router_table_source -and $null -eq $r.prov.router_table_date) 'codex provenance carries router reason and null retired table fields'
    Assert-True ($r.prov.disclosure_line -match '^MODEL_SELECTION: wiring-chunk -> gpt-6\.1-sol \(routine-coding, effort medium\): fixture reason; router: \S') 'codex disclosure line puts router reason after selection reason'
    $r = Invoke-CodexWrapper 'codex-escalate' @('-Category','complex-coding','-Protected','-EscalateFrom','gpt-6-luna')
    Assert-True ($r.exit -eq 0 -and $r.prov.resolved_model -eq 'gpt-6.1-sol' -and $r.prov.escalated_from -eq 'gpt-6-luna' -and $r.prov.protected -eq $true) 'codex wrapper -EscalateFrom moves one step up'
    Assert-True ($r.prov.disclosure_line -match '\(complex-coding, protected, escalated from gpt-6-luna, effort medium\)' -and $r.prov.router_reason -match 'Escalation') 'codex escalation disclosed'
    $frontierNoRequest = Invoke-CodexWrapper 'codex-frontier-no-request' @('-Tier','standard','-Model','gpt-6-astra')
    Assert-True ($frontierNoRequest.exit -ne 0 -and $frontierNoRequest.stderr -match 'FRONTIER_REQUEST_REQUIRED') 'codex wrapper refuses a frontier -Model without an approved request'
    $r = Invoke-CodexWrapper 'codex-override' @('-Tier','standard','-Model','gpt-6-luna')
    Assert-True ($r.exit -eq 0 -and $r.prov.requested_model -eq 'gpt-6-luna' -and @($r.prov.dispatch_attempts)[0].model -eq 'gpt-6-luna' -and $r.prov.override_reason -eq 'fixture reason' -and $r.prov.router_reason -match '^Explicit -Model override') 'codex wrapper -Model override launches the named model and records the reason'
    $r = Invoke-CodexWrapper 'codex-bad-override' @('-Tier','standard','-Model','gone-model')
    Assert-True ($r.exit -ne 0) 'codex wrapper unselectable -Model fails closed'
    $env:DT_FAKE_CODEX_MODE = 'limit'
    $r = Invoke-CodexWrapper 'codex-limit' @('-Tier','standard')
    Assert-True ($r.exit -ne 0 -and $r.prov.failure_category -eq 'environment' -and $r.prov.termination_reason -match '^ROUTER_LIMIT: codex ' -and $r.prov.vendor_block.vendor -eq 'codex') 'codex refusal records vendor block and environment failure'
    Assert-True ($r.prov.termination_reason -match '% used / .+% left' -and $r.prov.termination_reason -match ' ET') 'Codex chunk limit reason shows used/left and Eastern resume time'
    $env:DT_FAKE_CODEX_MODE = $null
    $r = Invoke-CodexWrapper 'codex-blocked-override' @('-Tier','standard','-Model','gpt-6-luna')
    Assert-True ($r.exit -ne 0 -and $r.prov.router_status -eq 'wait') 'blocked vendor stops explicit Codex override'
    Remove-Item -LiteralPath (Join-Path $state 'vendor-blocks.json')
    $env:DT_FAKE_CODEX_MODE = 'source-text'
    $r = Invoke-CodexWrapper 'codex-source-text' @('-Tier','standard')
    Assert-True ($r.exit -ne 0 -and $r.prov.failure_category -eq 'environment' -and $r.prov.diagnosis -eq 'unexplained' -and -not $r.prov.vendor_block) 'Codex failed output with limit identifiers does not block vendor'
    $env:DT_FAKE_CODEX_MODE = 'too-large'
    $launchesBefore = @(Get-Content $launchLog).Count
    $r = Invoke-CodexWrapper 'codex-too-large' @('-Tier','standard')
    Assert-True ($r.exit -ne 0 -and $r.prov.failure_category -eq 'tooling' -and $null -eq $r.prov.diagnosis -and $r.prov.termination_reason -match '^CODEX_INPUT_TOO_LARGE: prompt is 1596376 characters; Codex accepts at most 1048576\.') 'Codex input_too_large is a tooling failure with both sizes'
    Assert-True ((@(Get-Content $launchLog).Count - $launchesBefore) -eq 1) 'Codex input_too_large is not retried'
    $alerts = @(Get-Content (Join-Path $state 'alert-log.jsonl') | ConvertFrom-Json | Where-Object { $_.key -eq ('input-too-large:codex:' + $r.prov.dispatch_id + ':1596376:1048576') })
    Assert-True ($alerts.Count -gt 0 -and $r.stderr -match 'The prompt is 1,596,376 characters; codex accepts at most 1,048,576\.') 'Codex input_too_large alert names the sizes'
    $env:DT_FAKE_CODEX_MODE = 'too-large-echo'
    $r = Invoke-CodexWrapper 'codex-too-large-echo' @('-Tier','standard')
    Assert-True ($r.exit -ne 0 -and $r.prov.failure_category -eq 'environment' -and $r.prov.termination_reason -notmatch 'INPUT_TOO_LARGE') 'echoed input_too_large text before the last line does not classify'
    $env:DT_FAKE_CODEX_MODE = $null

    # 3. Claude chunk wrapper: router Claude lane, no fixed tier map.
    $fakeClaude = Join-Path $temp 'fake-claude.ps1'
    Write-Utf8 $fakeClaude @"
if (`$args -contains '--version') { Write-Output 'claude-cli fixture'; exit 0 }
[IO.File]::AppendAllText('$launchLog', "claude`n")
if (`$env:DT_FAKE_DISPATCH_COUNTER) {
    `$n = if (Test-Path `$env:DT_FAKE_DISPATCH_COUNTER) { [int](Get-Content `$env:DT_FAKE_DISPATCH_COUNTER) } else { 0 }
    `$n++; [IO.File]::WriteAllText(`$env:DT_FAKE_DISPATCH_COUNTER, [string]`$n)
    `$inputText = [Console]::In.ReadToEnd()
    [IO.File]::AppendAllText((`$env:DT_FAKE_DISPATCH_COUNTER + '.calls'), ((@{ args=`$args; prompt=`$inputText } | ConvertTo-Json -Compress) + "`n"))
    if (`$n -eq 1 -or `$env:DT_FAKE_DIAGNOSIS -in @('unexplained-fail','offline-timeout','incident')) { [Console]::Error.WriteLine('fixture vendor failure'); exit 1 }
}
if (`$env:DT_FAKE_CLAUDE_MODE -eq 'limit') { [Console]::Error.WriteLine('You have reached your usage limit. Resets at $fixtureResetEt'); exit 1 }
if (`$env:DT_FAKE_CLAUDE_MODE -eq 'max-turns') { Write-Output (@{ type='result'; subtype='error_max_turns'; is_error=`$true; result='Source mentions rate limit reached'; modelUsage=@{} } | ConvertTo-Json -Compress); exit 0 }
if (`$env:DT_FAKE_CLAUDE_MODE -eq 'json-limit') { Write-Output (@{ type='result'; subtype='error_during_execution'; is_error=`$true; result='Claude AI usage limit reached|$fixtureResetEpoch'; modelUsage=@{} } | ConvertTo-Json -Compress); exit 0 }
`$stdin = [Console]::In.ReadToEnd()
`$ran = [string]`$args[[Array]::IndexOf([object[]]`$args, '--model') + 1]
`$usage = [ordered]@{}; `$usage[`$ran] = @{ inputTokens = 1; outputTokens = 1; costUSD = 0.01 }
`$message = @'
$report
'@
if (`$env:DT_FAKE_DIAGNOSIS -eq 'unexplained-invalid') { `$message = 'invalid report' }
if (`$stdin -like '*single word OK*') { `$message = 'OK' }
if (`$env:DT_FAKE_CLAUDE_MODE -eq 'stamp') { `$message = '[10:52:50] ' + `$message }
Write-Output (@{ type = 'result'; is_error = `$false; result = `$message; total_cost_usd = 0.01; modelUsage = `$usage } | ConvertTo-Json -Depth 5 -Compress)
"@
    function Invoke-ClaudeWrapper([string]$Name, [string[]]$Extra, [switch]$OmitEffort) {
        $out = Join-Path $temp "$Name.md"
        $errPath = Join-Path $temp "$Name.stderr.txt"
        $effortArgs = if ($OmitEffort) { @() } else { @('-Effort', (Get-WrapperEffort $Extra)) }
        $stdout = @(& pwsh -NoProfile -File (Join-Path $buildScripts 'invoke-claude-chunk.ps1') -ProjectPath $project -PromptPath $prompt -OutputPath $out -ClaudeCliPath $fakeClaude -SelectionReason 'fixture reason' -Attempt 1 -Json @effortArgs @Extra 2>$errPath)
        $code = $LASTEXITCODE
        $prov = if (Test-Path -LiteralPath "$out.provenance.json") { Get-Content -Raw -LiteralPath "$out.provenance.json" | ConvertFrom-Json } else { $null }
        return [pscustomobject]@{ exit = $code; prov = $prov; stdout = ($stdout -join "`n"); stderr = (Get-Content -Raw -LiteralPath $errPath) }
    }
    $missingEffort = Invoke-ClaudeWrapper 'claude-missing-effort' @('-Category','routine-coding') -OmitEffort
    Assert-True ($missingEffort.exit -ne 0 -and -not (Test-Path -LiteralPath (Join-Path $temp 'claude-missing-effort.md'))) 'Claude substantive wrapper without -Effort fails closed'
    $hard = Invoke-ClaudeWrapper 'claude-hard' @('-Category','planning','-Difficulty','hard','-DifficultyReason','Interacting constraints')
    Assert-True ($hard.exit -eq 0 -and $hard.prov.difficulty -eq 'hard' -and $hard.prov.difficulty_reason -eq 'Interacting constraints' -and $hard.prov.effort -eq 'high') 'Claude hard resolves and persists difficulty and reason'
    $bad = Invoke-ClaudeWrapper 'claude-hard-no-reason' @('-Category','planning','-Difficulty','hard')
    Assert-True ($bad.exit -ne 0 -and $bad.stderr -match 'DIFFICULTY_REASON_REQUIRED') 'Claude hard without reason refused'
    $r = Invoke-ClaudeWrapper 'claude-standard' @('-Tier','standard')
    Assert-True ($r.exit -eq 0 -and $r.prov.requested_model -eq 'claude-opus-5-5' -and $r.prov.resolved_model -eq 'claude-opus-5-5') 'claude wrapper -Tier standard resolves through the router Claude lane'
    Assert-True ($r.prov.category -eq 'routine-coding' -and $r.prov.router_reason -and $null -eq $r.prov.router_table_source -and $null -eq $r.prov.router_table_date -and $r.prov.PSObject.Properties['escalated_from']) 'claude provenance carries router fields'
    Assert-True ($r.prov.disclosure_line -match '^MODEL_SELECTION: wiring-chunk -> claude-opus-5-5 \(routine-coding, effort medium\): fixture reason; router: \S') 'claude disclosure line puts router reason after selection reason'
    $r = Invoke-ClaudeWrapper 'claude-complex' @('-Tier','complex')
    Assert-True ($r.exit -eq 0 -and $r.prov.requested_model -eq 'claude-opus-5-5' -and $r.prov.protected -eq $true) 'claude wrapper -Tier complex maps to complex-coding protected'
    $r = Invoke-ClaudeWrapper 'claude-escalate' @('-Category','complex-coding','-EscalateFrom','claude-sonnet-5')
    Assert-True ($r.exit -eq 0 -and $r.prov.requested_model -eq 'claude-opus-5-5' -and $r.prov.escalated_from -eq 'claude-sonnet-5') 'claude wrapper -EscalateFrom moves one step up'
    $r = Invoke-ClaudeWrapper 'claude-override' @('-Category','planning','-Model','claude-haiku-5-5')
    Assert-True ($r.exit -eq 0 -and $r.prov.requested_model -eq 'claude-haiku-5-5' -and $r.prov.router_reason -match '^Explicit -Model override') 'claude wrapper -Model override honored and disclosed'
    $env:DT_FAKE_CLAUDE_MODE = 'limit'
    $r = Invoke-ClaudeWrapper 'claude-limit' @('-Tier','standard')
    Assert-True ($r.exit -ne 0 -and $r.prov.failure_category -eq 'environment' -and $r.prov.termination_reason -match '^ROUTER_LIMIT: claude ' -and $r.prov.vendor_block.vendor -eq 'claude') 'claude refusal records vendor block and environment failure'
    Assert-True ($r.prov.termination_reason -match '% used / .+% left' -and $r.prov.termination_reason -match ' ET') 'Claude chunk limit reason shows used/left and Eastern resume time'
    $env:DT_FAKE_CLAUDE_MODE = $null
    $r = Invoke-ClaudeWrapper 'claude-blocked-override' @('-Tier','standard','-Model','claude-haiku-5-5')
    Assert-True ($r.exit -ne 0 -and $r.prov.router_status -eq 'wait') 'blocked vendor stops explicit Claude override'
    Remove-Item -LiteralPath (Join-Path $state 'vendor-blocks.json')
    $env:DT_FAKE_CLAUDE_MODE = 'max-turns'
    $r = Invoke-ClaudeWrapper 'claude-max-turns' @('-Tier','standard')
    Assert-True ($r.exit -ne 0 -and $r.prov.failure_category -eq 'tooling' -and -not $r.prov.vendor_block) 'Claude max-turns result mentioning rate limit does not block vendor'
    $env:DT_FAKE_CLAUDE_MODE = 'json-limit'
    $r = Invoke-ClaudeWrapper 'claude-json-limit' @('-Tier','standard')
    Assert-True ($r.exit -ne 0 -and $r.prov.failure_category -eq 'environment' -and $r.prov.vendor_block.vendor -eq 'claude') 'Claude JSON error result records vendor block'
    $env:DT_FAKE_CLAUDE_MODE = $null
    Remove-Item -LiteralPath (Join-Path $state 'vendor-blocks.json')
    $beforeSends = Get-TransportCount
    $validRoster = Get-Content -LiteralPath $rosterPath -Raw
    Write-Utf8 $rosterPath '{"schema_version":99}'
    $r = Invoke-ClaudeWrapper 'claude-review' @('-Category','code-review','-ReadOnly')
    Write-Utf8 $rosterPath $validRoster
    $parsed = $null; try { $parsed = $r.stdout | ConvertFrom-Json } catch { }
    Assert-True ($r.exit -eq 0 -and $r.prov.requested_model -eq 'claude-opus-5-5' -and $parsed -and $parsed.category -eq 'code-review') 'claude wrapper -Json keeps stdout one JSON object'
    Assert-True ($r.stderr -match 'ROUTER_ALERT: ' -and (Get-TransportCount) -gt $beforeSends) 'wrapper passes -SendAlerts and prints the ROUTER_ALERT line (fake transport)'
    Assert-True (([regex]::Matches($r.stderr, 'ROUTER_ALERT_TEST_TRANSPORT_ACTIVE')).Count -eq 1) 'test transport seam writes its stderr marker once per process'
    $claudeText = Get-Content -Raw -LiteralPath (Join-Path $buildScripts 'invoke-claude-chunk.ps1')
    Assert-True ($claudeText -notmatch "'(opus|sonnet|haiku)'" -and $claudeText -match 'Resolve-RouterModel -Category \$Category -Lane claude') 'claude wrapper has no fixed tier map'

    $env:DT_FAKE_CLAUDE_MODE = 'stamp'
    $stamped = Invoke-ClaudeWrapper 'claude-stamped-report' @('-Tier','standard')
    Assert-True ($stamped.exit -ne 0 -and -not $stamped.prov.pass) 'stamped Claude report fails closed'
    $stamped = Invoke-ClaudeWrapper 'claude-stamped-preflight' @('-Preflight')
    Assert-True ($stamped.exit -ne 0) 'stamped Claude OK fails preflight'
    $env:DT_FAKE_CLAUDE_MODE = $null
    # Only a successful launched preflight clears prior probes. Ordinary successful work and
    # Codex validation leave them alone. Other-vendor and non-probe alerts remain unresolved.
    . (Join-Path $repoRoot 'scripts/model-router/send-router-alert.ps1')
    foreach ($lane in @('codex','claude')) {
        $other = if ($lane -eq 'codex') { 'claude' } else { 'codex' }
        $null = Send-RouterAlert -Key "vendor-error:${lane}:probe-fixture" -Message 'fixture' -Vendor $lane -ErrorText 'probe fixture failure' -Probe -ChatToStderr
        $null = Send-RouterAlert -Key "vendor-error:${lane}:work-fixture" -Message 'fixture' -Vendor $lane -ErrorText 'work fixture failure' -ChatToStderr
        $null = Send-RouterAlert -Key "vendor-error:${other}:other-probe-fixture" -Message 'fixture' -Vendor $other -ErrorText 'other fixture failure' -Probe -ChatToStderr
        $r = if ($lane -eq 'codex') { Invoke-CodexWrapper "$lane-no-recovery" @('-Category','routine-coding') } else { Invoke-ClaudeWrapper "$lane-no-recovery" @('-Category','routine-coding') }
        Assert-True ($r.exit -eq 0 -and -not ((Get-Content (Join-Path $state 'alert-log.jsonl') -Raw) -match 'probe-recovered')) "$lane ordinary success does not clear probes"
        if ($lane -eq 'codex') {
            $r = Invoke-CodexWrapper 'codex-validation-no-recovery' @('-Preflight','-ValidateOnly')
            Assert-True ($r.exit -eq 0 -and -not ((Get-Content (Join-Path $state 'alert-log.jsonl') -Raw) -match 'probe-recovered')) 'Codex validation alone does not clear probes'
        }
        $before = Get-TransportCount
        $r = if ($lane -eq 'codex') { Invoke-CodexWrapper "$lane-recovery" @('-Preflight') } else { Invoke-ClaudeWrapper "$lane-recovery" @('-Preflight') }
        $parsed = $r.stdout | ConvertFrom-Json
        $clears = @(Get-Content (Join-Path $state 'alert-log.jsonl') | ConvertFrom-Json | Where-Object { $_.event -eq 'acknowledged' })
        Assert-True ($r.exit -eq 0 -and $parsed.pass -and $parsed.preflight -and $r.stderr -notmatch 'RECOVERY_FAILED') "$lane launched preflight succeeds with pure JSON"
        Assert-True ($clears.Count -eq 1 -and $clears[0].key -eq "vendor-error:${lane}:probe-fixture" -and $clears[0].reason -eq 'probe-recovered' -and (Get-TransportCount) -eq $before) "$lane recovery clears matching probe only without delivery"
        Remove-Item (Join-Path $state 'alert-log.jsonl') -Force
        $env:DT_FAKE_DIAGNOSIS = 'unexplained-fail'
        foreach ($call in 1..2) {
            $env:DT_FAKE_DISPATCH_COUNTER = Join-Path $temp "$lane-probe-failure-$call.counter"
            $failedProbe = if ($lane -eq 'codex') { Invoke-CodexWrapper "$lane-probe-failure-$call" @('-Preflight') } else { Invoke-ClaudeWrapper "$lane-probe-failure-$call" @('-Preflight') }
            Assert-True ($failedProbe.exit -ne 0 -and ($failedProbe.stdout | ConvertFrom-Json).diagnosis -eq 'unexplained') "$lane probe failure $call remains a failed pure JSON result"
        }
        $delivered = @(Get-Content (Join-Path $state 'alert-log.jsonl') | ConvertFrom-Json | Where-Object { $_.event -eq 'delivered' -and $_.key -like 'vendor-error:*' })
        Assert-True ($delivered.Count -eq 1 -and $delivered[0].probe -and $delivered[0].vendor -eq $lane -and $delivered[0].fingerprint) "$lane unique failed preflight dispatches share one delivery"
        $env:DT_FAKE_DIAGNOSIS = $null; $env:DT_FAKE_DISPATCH_COUNTER = $null
        $r = if ($lane -eq 'codex') { Invoke-CodexWrapper "$lane-next-success" @('-Preflight') } else { Invoke-ClaudeWrapper "$lane-next-success" @('-Preflight') }
        $clears = @(Get-Content (Join-Path $state 'alert-log.jsonl') | ConvertFrom-Json | Where-Object { $_.event -eq 'acknowledged' })
        Assert-True ($r.exit -eq 0 -and $clears.Count -eq 1 -and $clears[0].key -eq $delivered[0].key) "$lane next real preflight automatically clears its failure"
        $env:DT_FAKE_DIAGNOSIS = 'unexplained-fail'
        $env:DT_FAKE_DISPATCH_COUNTER = Join-Path $temp "$lane-probe-new-failure.counter"
        $r = if ($lane -eq 'codex') { Invoke-CodexWrapper "$lane-probe-new-failure" @('-Preflight') } else { Invoke-ClaudeWrapper "$lane-probe-new-failure" @('-Preflight') }
        $delivered = @(Get-Content (Join-Path $state 'alert-log.jsonl') | ConvertFrom-Json | Where-Object { $_.event -eq 'delivered' -and $_.key -like 'vendor-error:*' })
        Assert-True ($r.exit -ne 0 -and $delivered.Count -eq 2) "$lane failure after recovery can alert again within the hour"
        $env:DT_FAKE_DIAGNOSIS = $null; $env:DT_FAKE_DISPATCH_COUNTER = $null
        Remove-Item (Join-Path $state 'alert-log.jsonl') -Force
    }
    foreach ($lane in @('codex','claude')) {
        foreach ($limit in @(@('complex-coding', @(), 2700000), @('code-review', @(), 1800000), @('mechanical', @(), 600000), @('complex-coding', @('-TimeoutMs','120000'), 120000))) {
            $extra = @('-Category', $limit[0]) + @($limit[1])
            $r = if ($lane -eq 'codex') { Invoke-CodexWrapper "$lane-limit-$($limit[0])-$($limit[2])" $extra } else { Invoke-ClaudeWrapper "$lane-limit-$($limit[0])-$($limit[2])" $extra }
            Assert-True ([long]$r.prov.timeout_ms -eq $limit[2]) "$lane $($limit[0]) time limit is $($limit[2]) ms$(if ($limit[1].Count) { ' when set explicitly' } else { ' by default' })"
        }
        # -AdHoc: one-off work outside a dt-build run. No prompt envelope or report shape is required;
        # routing and provenance still apply. Without -AdHoc the same prompt is refused.
        $adhocPrompt = Join-Path $temp "$lane-adhoc-task.md"
        Write-Utf8 $adhocPrompt "Diagnose why the ECKS sync stalls. Reply in plain prose."
        $adhocOut = Join-Path $temp "$lane-adhoc.md"
        $wrapperPath = Join-Path $buildScripts "invoke-$lane-chunk.ps1"
        # Always the fixture CLI: without it the Claude lane would call the real claude.exe.
        $cliArgs = if ($lane -eq 'codex') { @('-CodexCliPath', $fakeCodex) } else { @('-ClaudeCliPath', $fakeClaude) }
        $env:DT_FAKE_DIAGNOSIS = 'unexplained-invalid'
        try {
            & pwsh -NoProfile -File $wrapperPath -ProjectPath $project -PromptPath $adhocPrompt -OutputPath $adhocOut -Category 'code-review' -Effort 'high' -SelectionReason 'one-off diagnosis' -AdHoc -Json @cliArgs *> $null
            $adhocExit = $LASTEXITCODE
            & pwsh -NoProfile -File $wrapperPath -ProjectPath $project -PromptPath $adhocPrompt -OutputPath (Join-Path $temp "$lane-adhoc-refused.md") -Category 'code-review' -Effort 'high' -SelectionReason 'one-off diagnosis' -Json @cliArgs *> $null
            $refusedExit = $LASTEXITCODE
        }
        finally { $env:DT_FAKE_DIAGNOSIS = $null }
        $adhocProv = if (Test-Path -LiteralPath "$adhocOut.provenance.json") { Get-Content -Raw -LiteralPath "$adhocOut.provenance.json" | ConvertFrom-Json } else { $null }
        Assert-True ($adhocExit -eq 0 -and $null -ne $adhocProv -and $adhocProv.category -eq 'code-review' -and $adhocProv.disclosure_line -match '^MODEL_SELECTION: adhoc-' -and @($adhocProv.output_shape_errors).Count -eq 0) "$lane -AdHoc runs a headerless prompt through the router (exit $adhocExit)"
        Assert-True ($refusedExit -ne 0) "$lane without -AdHoc still refuses a headerless prompt"
        # A prompt over the size limit is refused before anything is dispatched.
        $bigPrompt = Join-Path $temp "$lane-big-prompt.md"
        Write-Utf8 $bigPrompt ("Review these sources.`n" + ('x' * 2000))
        $launchesBefore = if (Test-Path -LiteralPath $launchLog) { @(Get-Content -LiteralPath $launchLog).Count } else { 0 }
        $env:DT_BUILD_PROMPT_MAX_CHARS = '1000'
        try {
            $bigErr = & pwsh -NoProfile -File $wrapperPath -ProjectPath $project -PromptPath $bigPrompt -OutputPath (Join-Path $temp "$lane-big.md") -Category 'code-review' -Effort 'high' -SelectionReason 'size guard' -AdHoc -Json @cliArgs 2>&1 | Out-String
            $bigExit = $LASTEXITCODE
        }
        finally { $env:DT_BUILD_PROMPT_MAX_CHARS = $null }
        $launchesAfter = if (Test-Path -LiteralPath $launchLog) { @(Get-Content -LiteralPath $launchLog).Count } else { 0 }
        Assert-True ($bigExit -ne 0 -and $bigErr -match 'PROMPT_TOO_LARGE' -and $bigErr -match 'sha256 pins' -and $launchesAfter -eq $launchesBefore) "$lane refuses an oversized prompt before dispatch (exit $bigExit)"
        if ($lane -eq 'codex') {
            # Reviewers use a real sandbox; the unchanged-tree check remains a backstop.
            $ro = Invoke-CodexWrapper 'codex-readonly' @('-Category','code-review','-ReadOnly')
            Assert-True ($ro.exit -eq 0 -and $ro.prov.sandbox -eq 'read-only') "a read-only Codex review uses the real sandbox (exit $($ro.exit); sandbox: $($ro.prov.sandbox); $($ro.stderr))"
            $readOnlyArgs = @(Get-Content -Raw -LiteralPath "$launchLog.args.json" | ConvertFrom-Json)
            Assert-True (($readOnlyArgs -join '|') -match '--sandbox\|read-only\|' -and ($readOnlyArgs -join '|') -notmatch 'danger-full-access|workspace-write') 'read-only launch never selects writable permissions'
            if ($env:OS -eq 'Windows_NT') { Assert-True ($ro.prov.windows_sandbox -eq 'mxc' -and $readOnlyArgs -contains 'windows.sandbox="mxc"') 'Windows read-only launch and provenance select MXC' }
            $env:DT_FAKE_CODEX_MODE = 'touch-project'
            try { $roBad = Invoke-CodexWrapper 'codex-readonly-writes' @('-Category','code-review','-ReadOnly') }
            finally { $env:DT_FAKE_CODEX_MODE = $null; Remove-Item -LiteralPath (Join-Path $project 'reviewer-wrote-this.txt') -Force -ErrorAction SilentlyContinue }
            Assert-True ($roBad.exit -ne 0 -and ($roBad.stdout + $roBad.stderr) -match 'CODEX_READONLY_VIOLATION') "a read-only Codex reviewer that writes into the project is rejected (exit $($roBad.exit); $($roBad.stderr))"
        }
        # Under dt-job a substantive call has no time limit, even when one is passed.
        $env:DT_JOB_ID = 'j-test'
        try { $r = if ($lane -eq 'codex') { Invoke-CodexWrapper "$lane-limit-dtjob" @('-Category','complex-coding','-TimeoutMs','600000') } else { Invoke-ClaudeWrapper "$lane-limit-dtjob" @('-Category','complex-coding','-TimeoutMs','600000') } }
        finally { $env:DT_JOB_ID = $null }
        Assert-True ([long]$r.prov.timeout_ms -eq [int]::MaxValue) "$lane has no time limit under dt-job ($($r.prov.timeout_ms))"
    }
    foreach ($lane in @('codex','claude')) {
        foreach ($case in @('offline-resume','offline-timeout','incident','offline-incident','unexplained-invalid','unexplained-success','unexplained-fail')) {
            Remove-Item (Join-Path $state 'vendor-status-cache.json'),(Join-Path $state 'vendor-blocks.json') -Force -ErrorAction SilentlyContinue
            # Each fixture represents a separate outage, despite its fixed clock.
            Remove-Item (Join-Path $state 'alert-log.jsonl') -Force -ErrorAction SilentlyContinue
            $env:DT_FAKE_DIAGNOSIS = $case
            $env:DT_FAKE_DISPATCH_COUNTER = Join-Path $temp "$lane-$case.counter"
            $before = Get-TransportCount
            $extra = @('-Category','routine-coding','-TimeoutMs',$(if ($case -eq 'offline-timeout') { '120000' } else { '600000' }))
            $r = if ($lane -eq 'codex') { Invoke-CodexWrapper "$lane-$case" $extra } else { Invoke-ClaudeWrapper "$lane-$case" $extra }
            $count = [int](Get-Content $env:DT_FAKE_DISPATCH_COUNTER)
            $success = $case -in @('offline-resume','unexplained-success')
            Assert-True (($r.exit -eq 0) -eq $success -and $r.prov.failure_category -eq $(if ($success) { $null } elseif ($case -eq 'unexplained-invalid') { 'model-output' } else { 'environment' })) "$lane $case result and final category"
            $want = if ($success -or $case -eq 'unexplained-invalid') { $null } elseif ($case -eq 'offline-incident') { 'vendor_incident' } elseif ($case -like 'offline*') { 'offline' } elseif ($case -in @('incident','offline-incident')) { 'vendor_incident' } else { 'unexplained' }
            Assert-True ($r.prov.diagnosis -eq $want) "$lane $case diagnosis in provenance"
            Assert-True ($count -eq $(if ($success -or $case -in @('unexplained-fail','unexplained-invalid')) { 2 } else { 1 })) "$lane $case bounded launch count"
            $parsed = if ($case -eq 'unexplained-invalid') { $r.prov } else { $r.stdout | ConvertFrom-Json }
            Assert-True ($r.stderr -match 'DT_BUILD_DISPATCH_SEAMS_ACTIVE') "$lane $case seam marker on stderr"
            Assert-True ($parsed.dispatch_id -eq $r.prov.dispatch_id -and $parsed.diagnosis -eq $want) "$lane $case returns diagnosis as one JSON result"
            $sleepPath = $env:DT_FAKE_DISPATCH_COUNTER + '.sleeps'
            $sleeps = @(if (Test-Path $sleepPath) { Get-Content $sleepPath })
            $sleepCount = if ($case -in @('offline-resume','offline-incident')) { 6 } elseif ($case -eq 'offline-timeout') { 2 } else { 0 }
            Assert-True ($sleeps.Count -eq $sleepCount -and @($sleeps | Where-Object { $_ -ne '60000' }).Count -eq 0) "$lane $case waits only in bounded 60-second offline intervals"
            if ($count -eq 2) {
                $calls = @(Get-Content ($env:DT_FAKE_DISPATCH_COUNTER + '.calls') | ConvertFrom-Json)
                $promptKept = if ($lane -eq 'codex') { ([string]$calls[1].prompt).StartsWith('CONTINUATION: this is dispatch attempt 2 of the same job') -and ([string]$calls[1].prompt).EndsWith([string]$calls[0].prompt) } else { $calls[0].prompt -ceq $calls[1].prompt }
                Assert-True ($promptKept -and ($calls[0].args -join '|') -ceq ($calls[1].args -join '|')) "$lane $case identical arguments and original prompt on retry (codex adds a continuation preamble)"
            }
            if (-not $success -and $case -ne 'unexplained-invalid') {
                $termination = if ($case -eq 'offline-timeout') { 'ROUTER_OFFLINE' } elseif ($case -in @('incident','offline-incident')) { 'ROUTER_VENDOR_INCIDENT' } else { 'ROUTER_UNEXPLAINED' }
                Assert-True ($r.prov.termination_reason -ceq $termination) "$lane $case exact termination string"
            }
            if ($case -in @('incident','offline-incident')) {
                $other = if ($lane -eq 'codex') { 'claude' } else { 'codex' }
                Assert-True ($r.prov.backup_pick.vendor -eq $other -and $r.prov.backup_pick.model -and $r.prov.dispatch_diagnosis.incident_id -eq 'fixture-incident') "$lane incident carries other-vendor backup and incident"
                Assert-True ($parsed.backup_pick.model -eq $r.prov.backup_pick.model -and $parsed.backup_pick.vendor -eq $other) "$lane incident result carries backup pick"
                $blocks = @(Get-Content -Raw (Join-Path $state 'vendor-blocks.json') | ConvertFrom-Json)
                Assert-True ($blocks[0].reason -eq 'vendor_incident') "$lane incident persists A5 record"
            }
            if ($case -in @('offline-resume','offline-incident','unexplained-fail')) {
                Assert-True ((Get-TransportCount) -gt $before) "$lane $case sends alert on reconnect or second failure"
                $events = @(Get-Content (Join-Path $state 'alert-log.jsonl') | ConvertFrom-Json)
                $keyPattern = if ($case -in @('offline-resume','offline-incident')) { '^router-offline:2026-10-01 10:00 ET$' } else { '^vendor-error:' + $lane + ':' + $r.prov.dispatch_id + '$' }
                Assert-True (@($events | Where-Object { $_.key -match $keyPattern }).Count -gt 0) "$lane $case alert key"
                Assert-True ($r.stderr -match 'ROUTER_ALERT:') "$lane $case chat copy on stderr"
            } else { Assert-True ((Get-TransportCount) -eq $before) "$lane $case sends no premature alert" }
            $rows = @(Get-Content (Join-Path $state 'outcomes.jsonl') | ConvertFrom-Json)
            $eventRows = @($rows | Where-Object { $_.key -like ($r.prov.dispatch_id + ':*') })
            $eventCount = if ($case -in @('offline-timeout','incident')) { 0 } else { 1 }
            Assert-True ($eventRows.Count -eq $eventCount) "$lane $case only nonterminal wrapper events"
            Assert-True (@($eventRows | Where-Object { $_.repo -ne (Split-Path -Leaf $project) -or $_.failure_category -ne 'environment' -or $_.diagnosis -ne $(if ($case -like 'offline*') { 'offline' } else { 'unexplained' }) }).Count -eq 0) "$lane $case event repo name and diagnosis"
            if ($case -eq 'unexplained-fail') {
                # Exercise the real provenance consumer with an isolated fixture build tree.
                $fixtureRun = Join-Path $project ('.dt-build/' + $lane + '-stopped')
                Write-Utf8 (Join-Path $fixtureRun 'piece.provenance.json') ($r.prov | ConvertTo-Json -Depth 8)
                $sources = Join-Path $temp 'outcome-sources.json'
                Write-Utf8 $sources (ConvertTo-Json -InputObject @($project))
                $updateLog = Join-Path $temp "$lane-outcome-update.log"
                & pwsh -NoProfile -File (Join-Path $repoRoot 'scripts/model-router/update-outcomes.ps1') -SourcesPath $sources -Json *> $updateLog
                Assert-True ($LASTEXITCODE -eq 0) "$lane stopped provenance updater passes"
                $duplicateRows = @(Get-Content (Join-Path $state 'outcomes.jsonl') | ConvertFrom-Json | Where-Object { $_.key -eq ($lane + '-stopped:piece.provenance:1') })
                Assert-True ($duplicateRows.Count -eq 0) "$lane correlated provenance adds no second outcome row"
                # An older record has no dispatch identity, so the scan derives its row.
                Write-Utf8 (Join-Path $fixtureRun 'piece.provenance.json') (($r.prov | Select-Object * -ExcludeProperty dispatch_id, logical_task_id) | ConvertTo-Json -Depth 8)
                & pwsh -NoProfile -File (Join-Path $repoRoot 'scripts/model-router/update-outcomes.ps1') -SourcesPath $sources -Json *> $updateLog
                Assert-True ($LASTEXITCODE -eq 0) "$lane legacy provenance updater passes"
                $derivedRows = @(Get-Content (Join-Path $state 'outcomes.jsonl') | ConvertFrom-Json | Where-Object { $_.key -eq ($lane + '-stopped:piece.provenance:1') })
                Assert-True ($derivedRows.Count -eq 1 -and $eventRows.Count -eq 1 -and $derivedRows[0].diagnosis -eq 'unexplained' -and $derivedRows[0].repo -eq $eventRows[0].repo) "$lane stopped piece has one wrapper row and one derived row with matching repo"
            }
            if ($case -eq 'unexplained-invalid') {
                Assert-True ($r.prov.termination_reason -match '_OUTPUT_INVALID:' -and -not $r.prov.dispatch_diagnosis -and $r.stderr -match '_OUTPUT_INVALID:') "$lane invalid retry keeps normal throw and provenance"
            }
        }
    }
    # -SingleDispatch: the same fixtures that relaunch above (offline recovery, unexplained retry) launch exactly one child.
    foreach ($lane in @('codex','claude')) {
        foreach ($case in @('offline-resume','unexplained-success','unexplained-fail')) {
            Remove-Item (Join-Path $state 'vendor-status-cache.json'),(Join-Path $state 'vendor-blocks.json'),(Join-Path $state 'alert-log.jsonl') -Force -ErrorAction SilentlyContinue
            $env:DT_FAKE_DIAGNOSIS = $case
            $env:DT_FAKE_DISPATCH_COUNTER = Join-Path $temp "$lane-$case-single.counter"
            $extra = @('-Category','routine-coding','-TimeoutMs','600000','-SingleDispatch')
            $r = if ($lane -eq 'codex') { Invoke-CodexWrapper "$lane-$case-single" $extra } else { Invoke-ClaudeWrapper "$lane-$case-single" $extra }
            $count = [int](Get-Content $env:DT_FAKE_DISPATCH_COUNTER)
            $branch = if ($case -like 'offline*') { 'offline' } else { 'unexplained' }
            Assert-True ($count -eq 1) "$lane $case -SingleDispatch launches exactly one child (launched $count)"
            Assert-True ($r.exit -ne 0 -and $r.prov.failure_category -ceq 'single-dispatch-refused' -and $r.prov.single_dispatch -eq $true -and $r.prov.single_dispatch_refused_branch -ceq $branch -and [string]$r.prov.termination_reason -match "_SINGLE_DISPATCH_REFUSED: ${branch}:") "$lane $case -SingleDispatch fails closed with a distinct category in provenance ($($r.prov.failure_category); $($r.prov.termination_reason))"
            $launches = if ($lane -eq 'codex') { @($r.prov.dispatch_attempts).Count } else { [int]$r.prov.dispatch_count }
            Assert-True ($launches -eq 1) "$lane $case -SingleDispatch provenance records one dispatch ($launches)"
        }
    }
    $env:DT_FAKE_DIAGNOSIS = $null
    $env:DT_FAKE_DISPATCH_COUNTER = $null
    Remove-Item (Join-Path $state 'vendor-status-cache.json'),(Join-Path $state 'vendor-blocks.json') -Force -ErrorAction SilentlyContinue

    # Approved roster: both wrappers keep their lane member, and a wait launches no model.
    $categories = @(Get-RouterDispatchCategories)
    Assert-True ($categories.Count -eq 12 -and @(@('math','analysis','classification-escalation') | Where-Object { $categories -notcontains $_ }).Count -eq 0) 'dispatch category list has all 12 including math, analysis and classification-escalation'
    foreach ($category in $categories | Where-Object { $_ -ne 'image-generation' }) {
        $job = Get-RouterCategoryJob -Category $category
        $codexMember = if ($roster.jobs.$job.first_vendor -eq 'codex') { $roster.jobs.$job.first } else { $roster.jobs.$job.backup }
        $claudeMember = if ($roster.jobs.$job.first_vendor -eq 'claude') { $roster.jobs.$job.first } else { $roster.jobs.$job.backup }
        Assert-True ((Resolve-CodexModel -Category $category -CachePath $cachePath -Strict) -eq $codexMember) "Resolve-CodexModel accepts $category"
        $codexResult = Invoke-CodexWrapper "roster-codex-$category" @('-Category',$category)
        $claudeResult = Invoke-ClaudeWrapper "roster-claude-$category" @('-Category',$category)
        Assert-True ($codexResult.exit -eq 0 -and $codexResult.prov.resolved_model -eq $codexMember -and $codexResult.prov.job -eq $job -and $codexResult.prov.vendor -eq 'codex' -and $codexResult.prov.effort -eq (Get-RouterTierEffort $roster.jobs.$job first standard) -and $codexResult.prov.disclosure_line -match ('effort ' + (Get-RouterTierEffort $roster.jobs.$job first standard))) "codex wrapper accepts $category and records roster job/vendor"
        Assert-True ($claudeResult.exit -eq 0 -and $claudeResult.prov.requested_model -eq $claudeMember -and $claudeResult.prov.job -eq $job -and $claudeResult.prov.vendor -eq 'claude' -and $claudeResult.prov.effort -eq (Get-RouterTierEffort $roster.jobs.$job first standard) -and $claudeResult.prov.disclosure_line -match ('effort ' + (Get-RouterTierEffort $roster.jobs.$job first standard))) "claude wrapper accepts $category and records roster job/vendor"
    }
    $topCodex = Resolve-RouterModel -Category analysis -Lane codex -EscalateFrom gpt-6.1-sol -Catalog (Get-Content -Raw -LiteralPath $cachePath | ConvertFrom-Json)
    $topClaude = Resolve-RouterModel -Category analysis -Lane claude -EscalateFrom claude-opus-5-5
    Assert-True ($topCodex.model -eq 'gpt-6.1-sol' -and $topClaude.model -eq 'claude-opus-5-5') 'escalation stops at top non-frontier model on both lanes'
    $codexTop = Invoke-CodexWrapper 'codex-top' @('-Category','analysis','-EscalateFrom','gpt-6.1-sol')
    $claudeTop = Invoke-ClaudeWrapper 'claude-top' @('-Category','analysis','-EscalateFrom','claude-opus-5-5')
    Assert-True ($codexTop.exit -eq 0 -and $codexTop.prov.resolved_model -eq 'gpt-6.1-sol' -and $claudeTop.exit -eq 0 -and $claudeTop.prov.requested_model -eq 'claude-opus-5-5') 'wrappers cannot retry past top non-frontier model'
    $driftPath = Join-Path $state 'drift-marks.json'
    Write-Utf8 $driftPath (@(@{ job='coder'; model='gpt-6.1-sol' }, @{ job='coder'; model='claude-opus-5-5' }) | ConvertTo-Json -Depth 4)
    $codexDriftOverride = Invoke-CodexWrapper 'codex-drift-override' @('-Category','complex-coding','-Model','gpt-6-luna')
    $claudeDriftOverride = Invoke-ClaudeWrapper 'claude-drift-override' @('-Category','complex-coding','-Model','claude-haiku-5-5')
    Assert-True ($codexDriftOverride.exit -eq 0 -and $codexDriftOverride.prov.requested_model -eq 'gpt-6-luna' -and $claudeDriftOverride.exit -eq 0 -and $claudeDriftOverride.prov.requested_model -eq 'claude-haiku-5-5') 'explicit overrides bypass constrained roster drift waits'
    Remove-Item -LiteralPath $driftPath
    $blockedUntil = [datetimeoffset]::UtcNow.AddHours(1).ToString('o')
    Write-Utf8 (Join-Path $state 'vendor-blocks.json') (@(
        @{ vendor='codex'; reset_at_utc=$blockedUntil },
        @{ vendor='claude'; reset_at_utc=$blockedUntil }
    ) | ConvertTo-Json -Depth 4)
    $launchesBefore = if (Test-Path -LiteralPath $launchLog) { @(Get-Content $launchLog).Count } else { 0 }
    foreach ($category in $categories) {
        $codexResult = Invoke-CodexWrapper "wait-codex-$category" @('-Category',$category)
        $claudeResult = Invoke-ClaudeWrapper "wait-claude-$category" @('-Category',$category)
        Assert-True ($codexResult.exit -ne 0 -and $codexResult.prov.router_status -eq 'wait' -and $codexResult.prov.failure_category -eq 'environment' -and $codexResult.prov.termination_reason -match '^ROUTER_WAIT: ' -and $codexResult.prov.job -eq (Get-RouterCategoryJob $category)) "codex wrapper accepts $category and fails closed on wait"
        Assert-True ($claudeResult.exit -ne 0 -and $claudeResult.prov.router_status -eq 'wait' -and $claudeResult.prov.failure_category -eq 'environment' -and $claudeResult.prov.termination_reason -match '^ROUTER_WAIT: ' -and $claudeResult.prov.job -eq (Get-RouterCategoryJob $category)) "claude wrapper accepts $category and fails closed on wait"
    }
    $launchesAfter = if (Test-Path -LiteralPath $launchLog) { @(Get-Content $launchLog).Count } else { 0 }
    Assert-True ($launchesAfter -eq $launchesBefore) 'blocked wrappers did not launch a model process'
    $imageResolverError = ''; try { [void](Resolve-CodexModel -Category image-generation -CachePath $cachePath -Strict) } catch { $imageResolverError = $_.Exception.Message }
    Assert-True ($imageResolverError -notmatch 'Unknown category' -and $imageResolverError -match 'No usable Codex model') 'Resolve-CodexModel accepts image-generation category'
    Remove-Item -LiteralPath (Join-Path $state 'vendor-blocks.json'), $rosterPath -Force
    $buildSkill = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'skills/dt-build/SKILL.md')
    Assert-True ($buildSkill -match 'resolve-model.ps1"? -Category <c> -SendAlerts -Json' -and $buildSkill -match 'matching its returned' -and $buildSkill -notmatch 'Lane default: stay in the orchestrator') 'dt-build uses roster dispatch without family lane default'

    # 4. Other consumers pass their fixed categories.
    $reviewRound = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'skills/dt-review/scripts/invoke-codex-round.ps1')
    $reviewPreflight = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'skills/dt-review/scripts/preflight-codex.ps1')
    Assert-True ($reviewRound -match 'Get-CodexReadOnlySandboxArguments' -and $reviewPreflight -match 'Get-CodexReadOnlySandboxArguments') 'dt-review round and preflight share the read-only sandbox arguments'
    $claudeReviewRound = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'skills/dt-review/scripts/invoke-claude-round.ps1')
    Assert-True ($reviewRound -match 'Resolve-CodexModel -Category planning' -and $reviewPreflight -match 'Resolve-CodexModel -Category planning -Protected:\(\$Tier -eq ''complex''\)' -and $reviewPreflight -notmatch 'mechanical' -and $claudeReviewRound -match 'Resolve-RouterModel -Category planning -Lane claude') 'dt-review rounds and preflight use planning with matching protection'
    $writing = Resolve-RouterModel -Category long-form-writing -Lane claude -SkipModelCheck
    Assert-True ($writing.protected -eq $true -and $writing.model -eq 'claude-opus-5-5') 'long-form-writing is protected by construction'
    foreach ($skill in @('dt-writing-draft','dt-writing-edit')) {
        Assert-True ((Get-Content -Raw -LiteralPath (Join-Path $repoRoot "skills/$skill/SKILL.md")) -match '-Category long-form-writing') "$skill routes model dispatch as long-form-writing"
    }
    $image = Resolve-RouterModel -Category image-generation -Lane codex -SkipModelCheck
    $genImage = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'skills/dt-image-gen/scripts/gen-image.sh')
    Assert-True ($image.model -eq 'gpt-image-2' -and $genImage -match '-Category image-generation -Lane codex' -and $genImage -match 'engine stays gpt-image-2') 'dt-image-gen records the advisory image-generation pick'

    # 5. Family alias mapping for dt-review's Claude invoker.
    $aliases = @{ 'claude-opus-5-5' = 'opus'; 'claude-sonnet-5' = 'sonnet'; 'claude-haiku-4-5-20251001' = 'haiku'; 'claude-fable-5-1' = 'fable' }
    foreach ($id in $aliases.Keys) { Assert-True ((Get-RouterAgentAlias -Model $id) -eq $aliases[$id]) "alias $id -> $($aliases[$id])" }
    Assert-True ($null -eq (Get-RouterAgentAlias -Model 'gpt-6.1-sol')) 'non-Claude model has no family alias'
    $pick = Resolve-RouterModel -Category routine-coding -Lane claude -SkipModelCheck
    $codexPick = Resolve-RouterModel -Category routine-coding -Lane codex -SkipModelCheck -Catalog (Get-Content -Raw -LiteralPath $cachePath | ConvertFrom-Json)
    Assert-True ($pick.agent_alias -eq 'opus' -and $null -eq $codexPick.agent_alias) 'router result carries agent_alias on the Claude lane only'

    # 6. Frontier spend alert: 10 points, once per run.
    . (Join-Path $repoRoot 'scripts/model-router/check-frontier-spend.ps1')
    $script:spendRequests = [System.Collections.Generic.List[object]]::new()
    $fake = {
        param($request)
        $script:spendRequests.Add($request)
        if ($request['kind'] -eq 'secret') { return 'fake-secret' }
        if ([string]$request['uri'] -like '*/users/@me/channels') { return [pscustomobject]@{ id = 'dm' } }
        return [pscustomobject]@{ id = 'fake-message'; owner_id = '1' }
    }
    $start = (Get-Date).ToUniversalTime().AddHours(-1)
    function New-Rollout([string]$Path, [string]$Model, [object[]]$Readings) {
        $lines = [System.Collections.Generic.List[string]]::new()
        $lines.Add((@{ type = 'turn_context'; timestamp = $start.AddMinutes(-90).ToString('o'); payload = @{ model = $Model } } | ConvertTo-Json -Compress -Depth 6))
        foreach ($reading in $Readings) {
            $lines.Add((@{ type = 'event_msg'; timestamp = $start.AddMinutes($reading[0]).ToString('o'); payload = @{ type = 'token_count'; rate_limits = @{ primary = @{ used_percent = $reading[1]; window_minutes = 10080 } } } } | ConvertTo-Json -Compress -Depth 6))
        }
        Write-Utf8 $Path (($lines -join "`n") + "`n")
    }
    $spendCodex = Join-Path $temp 'spend-codex'
    New-Rollout (Join-Path $spendCodex 'sessions/2026/09/27/rollout-frontier.jsonl') 'gpt-6-astra' @(@(-30, 5), @(2, 24), @(4, 33))
    New-Rollout (Join-Path $spendCodex 'sessions/2026/09/27/rollout-sol.jsonl') 'gpt-6.1-sol' @(@(1, 20), @(3, 27))
    $emptyClaude = Join-Path $temp 'spend-claude-empty'
    New-Item -ItemType Directory -Path $emptyClaude | Out-Null
    $spend = Test-FrontierSpend -RunStartedAt $start -RunId 'run-a' -RemainingMilestones 3 -CodexHome $spendCodex -ClaudeHome $emptyClaude -Transport $fake 6>$null
    $spendPost = @($script:spendRequests | Where-Object { [string]$_['uri'] -like '*/messages' } | Select-Object -Last 1)
    Assert-True ($spendPost.Count -eq 1 -and [string]$spendPost[0]['body'] -match 'Remaining work: 3 milestone\(s\)' -and $spend.remaining_milestones -eq 3) 'frontier-spend alert message shows remaining work'
    Assert-True ($spend.codex.frontier_points -eq 10 -and $spend.codex.total_points -eq 13) 'codex frontier points attributed from rate_limits.primary.used_percent'
    $liveLog = Join-Path $spendCodex 'sessions/2026/09/27/rollout-frontier.jsonl'
    $writer = [IO.FileStream]::new($liveLog,[IO.FileMode]::Open,[IO.FileAccess]::Write,[IO.FileShare]::ReadWrite)
    try {
        $liveSpend = Get-RouterCodexFrontierSpend -Since ([datetimeoffset]$start) -CodexHome $spendCodex -Frontier (Get-RouterFrontierModels)
        Assert-True ($liveSpend.frontier_points -eq 10) 'frontier spend reads a Codex log held open for writing'
    } finally { $writer.Dispose() }
    Assert-True ($spend.alert_fired -and $spend.alert_key -eq 'frontier-spend:run-a' -and @($spend.lanes_over) -contains 'codex' -and $script:spendRequests.Count -gt 0) 'frontier-spend alert fires at 10 points'
    $count = $script:spendRequests.Count
    $again = Test-FrontierSpend -RunStartedAt $start -RunId 'run-a' -CodexHome $spendCodex -ClaudeHome $emptyClaude -Transport $fake 6>$null
    Assert-True (-not $again.alert_fired -and $again.alert.deduped -and $script:spendRequests.Count -eq $count) 'frontier-spend alert fires once per run'
    $lowCodex = Join-Path $temp 'spend-codex-low'
    New-Rollout (Join-Path $lowCodex 'sessions/2026/09/27/rollout-frontier.jsonl') 'gpt-6-astra' @(@(1, 20), @(2, 29))
    $low = Test-FrontierSpend -RunStartedAt $start -RunId 'run-b' -CodexHome $lowCodex -ClaudeHome $emptyClaude -Transport $fake 6>$null
    Assert-True ($low.codex.frontier_points -eq 9 -and -not $low.alert_fired -and $null -eq $low.alert -and $script:spendRequests.Count -eq $count) 'below 10 points no alert'
    $spendClaude = Join-Path $temp 'spend-claude'
    $message = { param($id, $model, $out, $minutes) @{ type = 'assistant'; timestamp = $start.AddMinutes($minutes).ToString('o'); message = @{ id = $id; model = $model; usage = @{ input_tokens = 0; cache_creation_input_tokens = 0; cache_read_input_tokens = 0; output_tokens = $out } } } | ConvertTo-Json -Compress -Depth 6 }
    Write-Utf8 (Join-Path $spendClaude 'projects/p/session.jsonl') ((@(
        (& $message 'm1' 'claude-fable-5-1' 5000000 5), (& $message 'm1' 'claude-fable-5-1' 5000000 5),
        (& $message 'm2' 'claude-opus-5-5' 90000000 6), (& $message 'm0' 'claude-fable-5-1' 90000000 -10)) -join "`n") + "`n")
    $claudeSpend = Test-FrontierSpend -RunStartedAt $start -RunId 'run-c' -CodexHome (Join-Path $temp 'no-codex') -ClaudeHome $spendClaude -Transport $fake 6>$null
    Assert-True ($claudeSpend.claude.estimated_points -eq 10 -and @($claudeSpend.lanes_over) -contains 'claude' -and $claudeSpend.alert_fired) 'claude lane estimated from frontier weighted tokens'

    # 7. Acceptance ledger shows category and tolerates rows without it.
    $ledgerRepo = Join-Path $temp 'ledger-repo'
    New-Item -ItemType Directory -Path $ledgerRepo | Out-Null
    & git -C $ledgerRepo init -q
    & git -C $ledgerRepo config user.email 'fixture@example.invalid'
    & git -C $ledgerRepo config user.name 'Fixture'
    Write-Utf8 (Join-Path $ledgerRepo 'a.txt') 'a'
    & git -C $ledgerRepo add a.txt
    & git -C $ledgerRepo commit -q -m 'a'
    $sha = (& git -C $ledgerRepo rev-parse HEAD).Trim()
    $roadmap = Join-Path $temp 'roadmap.md'
    Write-Utf8 $roadmap "# Roadmap`n`n## Milestones`n`n| ID | Name |`n|----|------|`n| M01 | One |`n| M02 | Two |`n"
    $runFolder = Join-Path $temp 'run'
    Write-Utf8 (Join-Path $runFolder 'acceptance-rows.jsonl') ((@(
        ([ordered]@{ milestone_id = 'M01'; status = 'PASS'; commit_sha = $sha; tests = '1 passed'; category = 'complex-coding'; escalated = $true } | ConvertTo-Json -Compress),
        ([ordered]@{ milestone_id = 'M02'; status = 'PASS'; commit_sha = $sha; tests = '1 passed' } | ConvertTo-Json -Compress)) -join "`n") + "`n")
    $ledgerOut = Join-Path $temp 'ledger'
    & pwsh -NoProfile -File (Join-Path $buildScripts 'build-acceptance-ledger.ps1') -RoadmapPath $roadmap -WorkingTree $ledgerRepo -OutDir $ledgerOut -RunFolder $runFolder *> $null
    $ledgerMd = Get-Content -Raw -LiteralPath (Join-Path $ledgerOut 'build-acceptance-ledger.md')
    Assert-True ($LASTEXITCODE -eq 0 -and $ledgerMd -match '\| M01 \|[^\n]*category: complex-coding[^\n]*escalated: yes') 'ledger shows category and escalated when present'
    Assert-True ($ledgerMd -match '\| M02 \| YES \| YES \| YES \| PASS \|' -and ($ledgerMd -split "`n" | Where-Object { $_ -match '^\| M02 ' }) -notmatch 'category:') 'ledger tolerates rows without category'

    Write-Output "SUMMARY: $script:passed passed"
} finally {
    Remove-Item Env:DT_ROUTER_CLAUDE_SHIPPED_MODELS -ErrorAction SilentlyContinue
    $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS = $priorClaudeCredentials
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}
