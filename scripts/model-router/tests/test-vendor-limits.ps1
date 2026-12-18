Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../vendor-limits.ps1')
. (Join-Path $PSScriptRoot '../resolve-model.ps1')
$script:defaultClaudeFetcher = $script:RouterClaudeUsageFetcher
$script:defaultClaudeProbe = $script:RouterClaudeHeaderProbe
$script:passed = 0
function Assert-True { param([object]$Condition,[string]$Name) if (-not [bool]$Condition) { throw "FAIL: $Name" }; $script:passed++; Write-Output "PASS: $Name" }
$priorState = $env:DT_MODEL_ROUTER_STATE
$priorSessions = $env:DT_MODEL_ROUTER_CODEX_SESSIONS
$priorTransport = $env:DT_MODEL_ROUTER_ALERT_TRANSPORT
$temp = Join-Path ([IO.Path]::GetTempPath()) ('router-limits-' + [guid]::NewGuid().ToString('N'))
$state = Join-Path $temp 'state'
$sessions = Join-Path $temp 'sessions'
[IO.Directory]::CreateDirectory($state) | Out-Null
[IO.Directory]::CreateDirectory($sessions) | Out-Null
$env:DT_MODEL_ROUTER_STATE = $state
$env:DT_MODEL_ROUTER_CODEX_SESSIONS = $sessions
$transport = Join-Path $temp 'fake-transport.ps1'
Set-Content -LiteralPath $transport -Value 'param($request) return [pscustomobject]@{ id = "fake" }'
$env:DT_MODEL_ROUTER_ALERT_TRANSPORT = $transport
. (Join-Path $PSScriptRoot 'fixtures/router-test-codex-home.ps1')
$fixtureCodexHome = Enter-RouterTestCodexHome
# Quota readers return nothing under the fake-CLI root, and they are what this file tests. Sessions,
# credentials and the fetcher are all fixtures here, so no real account is reachable without it.
Remove-Item Env:DT_ROUTER_TEST_FAKE_CLI_ROOT -ErrorAction SilentlyContinue
foreach ($name in 'DT_JOB_ID','DT_JOB_DIR','DT_BUILD_COORDINATOR_ID') { Remove-Item "Env:$name" -ErrorAction SilentlyContinue }
$priorClaudeCredentials = $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS
try {
    foreach ($vendor in @('codex','claude')) {
        $summary = Format-RouterUsageMessage -Vendor $vendor -Usage ([pscustomobject]@{used_percent=2;resets_at_utc='2027-10-17T17:54:00Z'})
        Assert-True ($summary -ceq "${vendor}: 2% used / 98% left, resets Oct 17 1:54 PM ET") "$vendor exact summary and Eastern reset"
    }
    Assert-True ((Format-RouterUsageMessage -Vendor codex -Usage $null) -eq 'codex: unknown% used / unknown% left') 'missing reading is explicit rather than zero'
    foreach ($vendor in @('codex','claude')) {
        $emptyCli = & pwsh -NoProfile -File (Join-Path $PSScriptRoot '../vendor-limits.ps1') -Vendor $vendor -Json | ConvertFrom-Json
        Assert-True ($null -eq $emptyCli.used_percent -and $null -eq $emptyCli.left_percent -and $null -eq $emptyCli.usage) "$vendor CLI null reading remains null"
    }
    $codexIso = Test-RouterLimitRefusal -Vendor codex -Text 'ERROR: usage limit reached; try again at 2026-10-01T12:30:00Z.'
    Assert-True ($codexIso.refused -and $codexIso.reset_at_utc -eq '2026-10-01T12:30:00.0000000+00:00') 'Codex usage refusal parses try-again time'
    $codexEpoch = Test-RouterLimitRefusal -Vendor codex -Text 'rate_limit_exceeded: resets_at=1790857800'
    Assert-True ($codexEpoch.refused -and [datetimeoffset]$codexEpoch.reset_at_utc -eq [datetimeoffset]::FromUnixTimeSeconds(1790857800)) 'Codex rate limit parses epoch reset'
    $codexJson = Test-RouterLimitRefusal -Vendor codex -Text '{"error":"rate_limit_exceeded","resets_at":"2026-10-01T12:30:00Z"}'
    Assert-True ($codexJson.refused -and $codexJson.reset_at_utc -eq '2026-10-01T12:30:00.0000000+00:00') 'Codex JSON refusal parses quoted reset field'
    Assert-True ((Test-RouterLimitRefusal -Vendor codex -Text '{"type":"error","message":"rate limit reached; try again in 1 days 2 hours 3 minutes"}').refused) 'Codex final error event is a refusal'
    $claudeIso = Test-RouterLimitRefusal -Vendor claude -Text 'You have reached your usage limit. Resets at 2026-10-01T15:00:00-04:00'
    Assert-True ($claudeIso.refused -and $claudeIso.reset_at_utc -eq '2026-10-01T19:00:00.0000000+00:00') 'Claude usage refusal parses local offset'
    Assert-True ((Test-RouterLimitRefusal -Vendor claude -Text 'Usage limit reached.').refused) 'Claude refusal without reset uses default block duration'
    Assert-True (-not (Test-RouterLimitRefusal -Vendor codex -Text "failed output: rate_limits/usage_limit.ps1`nrate limiting middleware").refused) 'Codex transcript identifiers and rate limiting prose are not refusals'
    Assert-True (-not (Test-RouterLimitRefusal -Vendor claude -Text 'error_max_turns: result mentions rate limit in source text').refused) 'Claude max-turns result mentioning rate limit is not a refusal'
    $claudeEpoch = Test-RouterLimitRefusal -Vendor claude -Text 'Claude AI usage limit reached|1790857800'
    Assert-True ($claudeEpoch.refused -and [datetimeoffset]$claudeEpoch.reset_at_utc -eq [datetimeoffset]::FromUnixTimeSeconds(1790857800)) 'Claude pipe epoch reset parses'
    $codexRelative = Test-RouterLimitRefusal -Vendor codex -Text 'ERROR: usage limit reached; try again in 2 days 3 hours 4 minutes'
    Assert-True ($codexRelative.refused -and ([datetimeoffset]$codexRelative.reset_at_utc - [datetimeoffset]::UtcNow).TotalMinutes -gt 3059 -and ([datetimeoffset]$codexRelative.reset_at_utc - [datetimeoffset]::UtcNow).TotalMinutes -le 3064) 'Codex relative reset parses'
    Assert-True (-not (Test-RouterLimitRefusal -Vendor codex -Text 'Completed 100 requests successfully.').refused) 'ordinary output is not a limit refusal'
    # Wording the installed Codex CLI prints, and Claude API/CLI limit shapes.
    $codexHit = Test-RouterLimitRefusal -Vendor codex -Text ("ERROR: You" + [char]0x2019 + "ve hit your usage limit. Upgrade to Pro or try again in 4 days 2 hours.")
    Assert-True ($codexHit.refused -and ([datetimeoffset]$codexHit.reset_at_utc - [datetimeoffset]::UtcNow).TotalHours -gt 97.9 -and ([datetimeoffset]$codexHit.reset_at_utc - [datetimeoffset]::UtcNow).TotalHours -le 98.1) 'Codex hit-your-usage-limit message with partial relative reset'
    Assert-True ((Test-RouterLimitRefusal -Vendor codex -Text "ERROR: You've hit your usage limit. Visit https://chatgpt.com/codex/settings/usage to purchase more credits").refused) 'Codex hit-your-usage-limit with ASCII apostrophe'
    $minutes = Test-RouterLimitRefusal -Vendor codex -Text "ERROR: You've hit your usage limit. Try again in 45 minutes."
    Assert-True ($minutes.refused -and ([datetimeoffset]$minutes.reset_at_utc - [datetimeoffset]::UtcNow).TotalMinutes -gt 44 -and ([datetimeoffset]$minutes.reset_at_utc - [datetimeoffset]::UtcNow).TotalMinutes -le 46) 'Codex minutes-only relative reset'
    Assert-True ((Test-RouterLimitRefusal -Vendor claude -Text 'API Error: 429 {"type":"error","error":{"type":"rate_limit_error","message":"This request would exceed the rate limit for your organization"}}').refused) 'Claude 429 rate_limit_error is a refusal'
    Assert-True ((Test-RouterLimitRefusal -Vendor claude -Text "5-hour limit reached - resets 3pm").refused) 'Claude 5-hour limit message is a refusal'
    Assert-True ((Test-RouterLimitRefusal -Vendor claude -Text "You've hit your limit - resets 3pm").refused) 'Claude hit-your-limit message is a refusal'
    Assert-True (-not (Test-RouterLimitRefusal -Vendor codex -Text 'ERROR: tests failed: test_rate_limit_exceeded_returns_429').refused) 'test identifiers containing rate_limit_exceeded are not refusals'
    $dated = Test-RouterLimitRefusal -Vendor codex -Text "ERROR: You've hit your usage limit. Upgrade to Pro or try again at Oct 2nd, 2027 3:04 PM."
    Assert-True ($dated.refused -and ([datetimeoffset]$dated.reset_at_utc).ToLocalTime().ToString('yyyy-MM-dd HH:mm') -eq '2027-10-02 15:04') 'Codex English dated reset parses as local time'
    $clockOnly = Test-RouterLimitRefusal -Vendor codex -Text "ERROR: You've hit your usage limit. Try again at 3:04 PM."
    $delta = ([datetimeoffset]$clockOnly.reset_at_utc - [datetimeoffset]::UtcNow).TotalHours
    Assert-True ($clockOnly.refused -and $delta -gt 0 -and $delta -le 24 -and ([datetimeoffset]$clockOnly.reset_at_utc).ToLocalTime().ToString('HH:mm') -eq '15:04') 'Codex clock-only reset is the next occurrence'
    Assert-True ((Test-RouterLimitRefusal -Vendor codex -Text 'ERROR: Your workspace is out of credits.').refused -and (Test-RouterLimitRefusal -Vendor codex -Text "ERROR: You've hit your spend cap set by the owner of your workspace.").refused) 'Codex workspace credit and spend-cap messages are refusals'
    Assert-True ($null -eq (Get-RouterCodexUsage) -and -not (Get-RouterVendorBlocked -Vendor codex)) 'no logs leave Codex available'
    $fixture = Join-Path $PSScriptRoot 'fixtures/codex-sessions/2026/09/28/rollout-usage.jsonl'
    $file = Join-Path $sessions '2026/09/28/rollout-usage.jsonl'
    [IO.Directory]::CreateDirectory((Split-Path -Parent $file)) | Out-Null
    Copy-Item -LiteralPath $fixture -Destination $file
    $lines = [IO.File]::ReadAllLines($file)
    [IO.File]::WriteAllText($file,$lines[0] + "`n")
    $usage = Get-RouterCodexUsage
    Assert-True ($usage.used_percent -eq 94.9 -and $usage.source_file -eq $file -and $usage.observed_at_utc -eq '2026-09-28T10:00:00.0000000+00:00' -and -not (Get-RouterVendorBlocked -Vendor codex)) '94.9 percent parses and remains available'
    [IO.File]::AppendAllText($file,$lines[1] + "`n")
    Assert-True ((Get-RouterCodexUsage).used_percent -eq 95 -and (Get-RouterVendorBlocked -Vendor codex)) '95 percent blocks Codex'
    Assert-True ((Get-RouterGuardPercent -Vendor codex -Category mechanical) -eq 99 -and (Get-RouterGuardPercent -Vendor codex -Category code-review) -eq 98 -and (Get-RouterGuardPercent -Vendor codex -Category routine-coding) -eq 95 -and (Get-RouterGuardPercent -Vendor codex) -eq 95) 'Codex guard is 99 mechanical, 98 code-review, 95 otherwise'
    Assert-True ((Get-RouterGuardPercent -Vendor claude -Category mechanical) -eq 95) 'Claude guard stays 95 for every category'
    Assert-True (-not (Get-RouterVendorBlocked -Vendor codex -Category mechanical) -and -not (Get-RouterVendorBlocked -Vendor codex -Category code-review) -and (Get-RouterVendorBlocked -Vendor codex -Category complex-coding)) '95 percent leaves Codex open for mechanical and code-review only'
    $env:DT_ROUTER_GUARD_OVERRIDE = 'codex'
    try { Assert-True ((Get-RouterGuardPercent -Vendor codex -Category mechanical) -eq 100 -and -not (Get-RouterVendorBlocked -Vendor codex -Category complex-coding)) 'override still raises every Codex category to 100' }
    finally { Remove-Item Env:DT_ROUTER_GUARD_OVERRIDE -ErrorAction SilentlyContinue }
    $grantScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'guard-override.ps1'
    $null = & pwsh -NoProfile -File $grantScript -Vendor codex -Reason 'test approval' -Hours 1
    Assert-True ((Get-RouterGuardPercent -Vendor codex -Category complex-coding) -eq 100 -and -not (Get-RouterVendorBlocked -Vendor codex -Category complex-coding) -and (Get-RouterGuardPercent -Vendor claude) -eq 95) 'shared override file lifts only the granted vendor to 100 for every process'
    $null = & pwsh -NoProfile -File $grantScript -Clear
    Assert-True ((Get-RouterGuardPercent -Vendor codex -Category complex-coding) -eq 95 -and (Get-RouterVendorBlocked -Vendor codex -Category complex-coding)) 'clearing the override restores the 95 guard'
    Write-RouterJsonAtomic -Path (Join-Path $state 'guard-override.json') -Value ([pscustomobject]@{ grants=@([pscustomobject]@{ vendor='codex'; expires_at_utc=[datetimeoffset]::UtcNow.AddMinutes(-1).ToString('o'); reason='old' }) })
    Assert-True ((Get-RouterGuardPercent -Vendor codex) -eq 95) 'expired override grant is ignored'
    $stream = [IO.FileStream]::new($file,[IO.FileMode]::Open,[IO.FileAccess]::Write,[IO.FileShare]::ReadWrite)
    try { Assert-True ((Get-RouterCodexUsage).used_percent -eq 95) 'live writer does not prevent shared read' }
    finally { $stream.Dispose() }
    $row = $lines[1] | ConvertFrom-Json
    $row.payload.rate_limits.primary.resets_at = [datetimeoffset]::UtcNow.AddMinutes(-1).ToUnixTimeSeconds()
    [IO.File]::WriteAllText($file,($row | ConvertTo-Json -Compress -Depth 10) + "`n")
    Assert-True ((Get-RouterCodexUsage).used_percent -eq 0 -and -not (Get-RouterVendorBlocked -Vendor codex)) 'past reset zeroes usage'
    $older = Join-Path $sessions '2026/09/27/rollout-old.jsonl'
    [IO.Directory]::CreateDirectory((Split-Path -Parent $older)) | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures/codex-sessions/2026/09/27/rollout-old.jsonl') -Destination $older
    [IO.File]::SetLastWriteTimeUtc($older,[datetime]::UtcNow.AddHours(-1))
    [IO.File]::SetLastWriteTimeUtc($file,[datetime]::UtcNow)
    Assert-True ((Get-RouterCodexUsage).source_file -eq $file) 'newest log selected over older day'
    Remove-Item -LiteralPath $file,$older
    $reset = [datetimeoffset]::UtcNow.AddMinutes(30)
    $block = Add-RouterVendorBlock -Vendor claude -ResetAtUtc $reset -Reason 'limit refused'
    Assert-True ((Get-RouterVendorBlocked -Vendor claude) -and $block.reason -eq 'limit refused' -and [datetimeoffset]$block.reset_at_utc -eq $reset) 'refusal uses supplied reset time'
    $block = Add-RouterVendorBlock -Vendor claude -Reason 'no reset'
    $length = ([datetimeoffset]$block.reset_at_utc - [datetimeoffset]$block.blocked_at_utc).TotalSeconds
    Assert-True ($length -ge 3599 -and $length -le 3601) 'refusal without reset lasts one hour'
    $entries = @(Read-RouterJsonArray -Path (Join-Path $state 'vendor-blocks.json'))
    Assert-True ($entries.Count -eq 1 -and $entries[0].reason -eq 'no reset') 'new block replaces prior vendor entry'
    $null = Add-RouterVendorBlock -Vendor codex -ResetAtUtc ([datetimeoffset]::UtcNow.AddMinutes(-1)) -Reason 'expired'
    Assert-True (-not (Get-RouterVendorBlocked -Vendor codex)) 'expired block ignored'
    $null = Add-RouterVendorBlock -Vendor claude -Reason 'replacement'
    $entries = @(Read-RouterJsonArray -Path (Join-Path $state 'vendor-blocks.json'))
    Assert-True ($entries.Count -eq 1 -and $entries[0].reason -eq 'replacement') 'next write prunes expired blocks'
    $null = Add-RouterVendorBlock -Vendor claude -ResetAtUtc ([datetimeoffset]::UtcNow.AddMinutes(-1)) -Reason 'expired Claude'
    $catalog = [pscustomobject]@{ models=@([pscustomobject]@{slug='gpt-6-sol';visibility='list'}) }
    $null = Add-RouterVendorBlock -Vendor codex -Reason 'v1 Codex limit'
    $pick = Resolve-RouterModel -SkipModelCheck -Category complex-coding -Lane codex -Catalog $catalog
    Assert-True ($pick.status -eq 'wait' -and $null -eq $pick.model -and $pick.roster_source -eq 'default') 'pre-approval constrained blocked Codex waits'
    $pick = Resolve-RouterModel -SkipModelCheck -Category complex-coding -Catalog $catalog
    Assert-True ($pick.status -eq 'ok' -and $pick.vendor -eq 'claude') 'pre-approval blocked first choice uses backup'
    $pick = Resolve-RouterModel -SkipModelCheck -Category image-generation -Catalog $catalog
    Assert-True ($pick.status -eq 'wait' -and $null -eq $pick.model) 'pre-approval blocked image generation waits'
    $null = Add-RouterVendorBlock -Vendor claude -Reason 'v1 Claude limit'
    $pick = Resolve-RouterModel -SkipModelCheck -Category complex-coding -Catalog $catalog
    Assert-True ($pick.status -eq 'wait' -and $null -eq $pick.model) 'pre-approval both blocked waits'
    $null = Add-RouterVendorBlock -Vendor codex -ResetAtUtc ([datetimeoffset]::UtcNow.AddMinutes(-1)) -Reason 'clear Codex'
    $null = Add-RouterVendorBlock -Vendor claude -ResetAtUtc ([datetimeoffset]::UtcNow.AddMinutes(-1)) -Reason 'clear Claude'
    $roster = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../../references/model-router/default-roster.json') -Raw | ConvertFrom-Json -Depth 20
    $roster.approved = $true; $roster.approved_at = [datetimeoffset]::UtcNow.ToString('o')
    $roster | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $state 'roster.json')
    [IO.File]::WriteAllText($file,$lines[1] + "`n")
    $pick = Resolve-RouterModel -SkipModelCheck -Category complex-coding -Catalog $catalog
    Assert-True ($pick.roster_source -eq 'state' -and $pick.model -eq 'claude-opus-5-5' -and $pick.vendor -eq 'claude') 'approved roster sends blocked Codex coder to Claude backup'
    $null = Add-RouterVendorBlock -Vendor claude -Reason 'limit refused'
    $pick = Resolve-RouterModel -SkipModelCheck -Category complex-coding -Catalog $catalog
    Assert-True ($pick.status -eq 'wait' -and $null -eq $pick.model) 'both vendors blocked make resolver wait'
    $cli = & pwsh -NoProfile -File (Join-Path $PSScriptRoot '../vendor-limits.ps1') -Vendor claude -Json | ConvertFrom-Json
    Assert-True ($cli.vendor -eq 'claude' -and $cli.blocked -and $cli.reason -eq 'limit refused' -and $null -eq $cli.used_percent) 'CLI returns vendor limit status JSON'
    $cliReset = [datetimeoffset]::UtcNow.AddMinutes(20).ToString('o')
    $recorded = & pwsh -NoProfile -File (Join-Path $PSScriptRoot '../vendor-limits.ps1') -RecordBlock -Vendor codex -ResetAtUtc $cliReset -Reason 'CLI refusal' -Json | ConvertFrom-Json
    Assert-True ($recorded.blocked -and $recorded.reason -eq 'CLI refusal' -and @(Read-RouterJsonArray -Path (Join-Path $state 'vendor-blocks.json') | Where-Object { $_.vendor -eq 'codex' -and $_.reason -eq 'CLI refusal' }).Count -eq 1) 'CLI records refusal with reset time'
    $priorClaudeCredentials = $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS
    $credentialsPath = Join-Path $temp 'fixture-credentials.json'
    $cachePath = Join-Path $state 'claude-usage.json'
    $script:claudeFetchCalls = 0
    $script:claudePercent = 67.0
    $script:claudeReset = [datetimeoffset]::UtcNow.AddDays(3).ToString('o')
    $script:RouterClaudeUsageFetcher = {
        param($token)
        $script:claudeFetchCalls++
        return [pscustomobject]@{
            seven_day=[pscustomobject]@{ utilization=$script:claudePercent; resets_at=$script:claudeReset }
            five_hour=[pscustomobject]@{ utilization=8.0; resets_at=[datetimeoffset]::UtcNow.AddHours(2).ToString('o') }
        }
    }
    $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS = $credentialsPath
    $credentials = [pscustomobject]@{ claudeAiOauth=[pscustomobject]@{ accessToken='fixture-token-never-cache'; expiresAt=[datetimeoffset]::UtcNow.AddHours(1).ToUnixTimeMilliseconds() } }
    Write-RouterJsonAtomic -Path $credentialsPath -Value $credentials
    Remove-Item -LiteralPath (Join-Path $state 'vendor-blocks.json') -Force
    $usage = Get-RouterClaudeUsage
    Assert-True ($usage.used_percent -eq 67 -and $usage.session_percent -eq 8 -and -not (Get-RouterVendorBlocked -Vendor claude)) 'Claude 67 percent and session parse without blocking'
    Assert-True ((Test-Path -LiteralPath $cachePath) -and [IO.File]::ReadAllText($cachePath) -notmatch 'fixture-token-never-cache') 'Claude cache written without token'
    Assert-True ($usage.source -eq 'oauth-usage' -and ([datetimeoffset]$usage.resets_at_utc).Offset -eq [timespan]::Zero -and @($usage.PSObject.Properties).Count -eq 7 -and $usage.credential_locator_identity -eq (Get-RouterClaudeCredentialIdentity)) 'Claude reading has six quota fields plus nonsecret locator identity and UTC reset'
    $calls = $script:claudeFetchCalls
    $cached = Get-RouterClaudeUsage
    Assert-True ($script:claudeFetchCalls -eq $calls) 'fresh Claude cache skips fetch'
    Assert-True ($cached.used_percent -is [double] -and $cached.resets_at_utc -is [string] -and $cached.observed_at_utc -is [string] -and $cached.session_resets_at_utc -is [string]) 'Claude cache returns double percentages and ISO strings'
    $usage.observed_at_utc = [datetimeoffset]::UtcNow.AddMinutes(-6).ToString('o')
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    $null = Get-RouterClaudeUsage
    Assert-True ($script:claudeFetchCalls -eq $calls + 1) 'stale Claude cache fetches'
    Remove-Item -LiteralPath $cachePath
    $script:claudePercent = 96
    Assert-True ((Get-RouterVendorBlocked -Vendor claude)) 'Claude 96 percent blocks'
    $cli = & pwsh -NoProfile -File (Join-Path $PSScriptRoot '../vendor-limits.ps1') -Vendor claude -Json | ConvertFrom-Json
    Assert-True ($cli.blocked -and $cli.reason -eq 'Claude weekly usage at or above 95%' -and $cli.session_percent -eq 8 -and $cli.resets_at_utc) 'Claude CLI uses cached weekly reading and reason'
    Assert-True ($cli.used_percent -eq 96 -and $cli.left_percent -eq 4 -and $cli.usage -ceq '96% used / 4% left') 'Claude CLI preserves main used/left contract'
    Assert-True (-not $cli.PSObject.Properties['remaining_percent'] -and -not $cli.PSObject.Properties['summary']) 'CLI keeps one authoritative used/left contract'
    $pick = Resolve-RouterModel -Category routine-coding -Lane claude -Catalog $catalog -SkipModelCheck
    Assert-True ($pick.status -eq 'wait' -and $pick.reason -match 'claude: 96% used / 4% left, resets .+ ET') 'resolver quota wait names used and remaining with Eastern reset'
    $human = & pwsh -NoProfile -File (Join-Path $PSScriptRoot '../vendor-limits.ps1') -Vendor claude
    Assert-True ($human -match '^claude: 96% used / 4% left, resets .+ ET; blocked$' -and $human -notmatch 'T\d{2}:\d{2}') 'human CLI shows Eastern summary rather than UTC fields'

    $usage = Read-RouterJsonObject -Path $cachePath
    $usage.used_percent = 95
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    Assert-True ((Get-RouterVendorBlocked -Vendor claude)) 'Claude exact 95 percent threshold blocks'
    $usage.used_percent = 67; $usage.session_percent = 100
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    Assert-True (-not (Get-RouterVendorBlocked -Vendor claude)) 'Claude session limit is informational for routing'
    Remove-Item -LiteralPath $cachePath
    $credentials.claudeAiOauth.expiresAt = [datetimeoffset]::UtcNow.AddMinutes(-1).ToUnixTimeMilliseconds()
    Write-RouterJsonAtomic -Path $credentialsPath -Value $credentials
    $calls = $script:claudeFetchCalls
    Assert-True ($null -eq (Get-RouterClaudeUsage) -and $script:claudeFetchCalls -eq $calls) 'expired Claude token never fetches'
    $usage.used_percent = 98
    $usage.observed_at_utc = [datetimeoffset]::UtcNow.AddMinutes(-10).ToString('o')
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    $retained = Get-RouterClaudeUsage
    Assert-True ($retained.used_percent -eq 98 -and $retained.observed_at_utc -eq $usage.observed_at_utc -and $script:claudeFetchCalls -eq $calls -and (Get-RouterVendorBlocked -Vendor claude)) 'expired token preserves known ceiling and original observation until reset without fetching'
    $usage.used_percent = 67
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    Assert-True ($null -eq (Get-RouterClaudeUsage)) 'expired token does not represent old under-limit reading as availability'
    $usage.used_percent = 98
    $savedReset = $usage.resets_at_utc
    $usage.resets_at_utc = [datetimeoffset]::UtcNow.AddMinutes(-1).ToString('o')
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    Assert-True ($null -eq (Get-RouterClaudeUsage)) 'expired token does not retain ceiling beyond reset'
    $usage.resets_at_utc = $savedReset
    Remove-Item -LiteralPath $cachePath
    $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS = Join-Path $temp 'missing.json'
    Assert-True ($null -eq (Get-RouterClaudeUsage)) 'missing Claude credentials return unknown'
    $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS = $credentialsPath
    Set-Content -LiteralPath $credentialsPath -Value '{broken'
    Assert-True ($null -eq (Get-RouterClaudeUsage)) 'unparsable Claude credentials return unknown'
    $credentials.claudeAiOauth.expiresAt = [datetimeoffset]::UtcNow.AddHours(1).ToUnixTimeMilliseconds()
    $credentials.claudeAiOauth.accessToken = ''
    Write-RouterJsonAtomic -Path $credentialsPath -Value $credentials
    Assert-True ($null -eq (Get-RouterClaudeUsage) -and $script:claudeFetchCalls -eq $calls) 'absent Claude token never fetches'
    $credentials.claudeAiOauth.accessToken = 'fixture-token-never-cache'
    Write-RouterJsonAtomic -Path $credentialsPath -Value $credentials
    $usage.used_percent = 67
    $usage.observed_at_utc = [datetimeoffset]::UtcNow.AddMinutes(-6).ToString('o')
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    $script:RouterClaudeUsageFetcher = { param($token) $script:claudeFetchCalls++; throw 'fixture failure' }
    Assert-True ((Get-RouterClaudeUsage).used_percent -eq 67) 'Claude fetch failure falls back to stale cache'
    Remove-Item -LiteralPath $cachePath
    Assert-True ($null -eq (Get-RouterClaudeUsage)) 'Claude fetch failure without cache returns unknown'
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    $script:RouterClaudeUsageFetcher = { param($token) return [pscustomobject]@{ seven_day=[pscustomobject]@{ utilization='invalid'; resets_at='invalid' } } }
    Assert-True ((Get-RouterClaudeUsage).used_percent -eq 67) 'Claude parse failure falls back to stale cache'
    $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS = Join-Path $temp 'missing.json'
    Assert-True ($null -eq (Get-RouterClaudeUsage)) 'stale cache does not mask missing credentials'
    $usage.observed_at_utc = [datetimeoffset]::UtcNow.ToString('o')
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    Assert-True ($null -eq (Get-RouterClaudeUsage)) 'fresh cache cannot follow a changed credential locator'
    $usage.credential_locator_identity = Get-RouterClaudeCredentialIdentity
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    Assert-True ((Get-RouterClaudeUsage).used_percent -eq 67) 'fresh cache may precede unavailable credentials at the same locator'
    $usage.resets_at_utc = [datetimeoffset]::UtcNow.AddMinutes(-1).ToString('o')
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    Assert-True ((Get-RouterClaudeUsage).used_percent -eq 0) 'past Claude cached reset zeroes weekly usage'
    $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS = $credentialsPath
    Remove-Item -LiteralPath $cachePath
    $script:RouterClaudeUsageFetcher = { param($token) return [pscustomobject]@{ seven_day=[pscustomobject]@{ utilization=96; resets_at=[datetimeoffset]::UtcNow.AddMinutes(-1).ToString('o') } } }
    $usage = Get-RouterClaudeUsage
    Assert-True ($usage.used_percent -eq 0 -and $null -eq $usage.session_percent -and $null -eq $usage.session_resets_at_utc) 'past Claude fetched reset zeroes usage and optional session is null'
    $usage.used_percent = 67; $usage.resets_at_utc = [datetimeoffset]::UtcNow.AddDays(3).ToString('o')
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    $null = Add-RouterVendorBlock -Vendor claude -Reason 'refusal wins'
    Assert-True ((Get-RouterVendorBlocked -Vendor claude)) 'Claude refusal still blocks at 67 percent'
    $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS = $priorClaudeCredentials
    # Resume selection uses only fixture state, usage cache and session logs.
    $usage.credential_locator_identity = Get-RouterClaudeCredentialIdentity
    Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $state 'vendor-blocks.json') -ErrorAction SilentlyContinue
    $usage.used_percent = 96
    $usage.observed_at_utc = [datetimeoffset]::UtcNow.ToString('o')
    $usage.resets_at_utc = [datetimeoffset]::UtcNow.AddHours(2).ToString('o')
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    $later = [datetimeoffset]::UtcNow.AddHours(4)
    $null = Add-RouterVendorBlock -Vendor claude -ResetAtUtc $later -Reason 'refusal'
    $resume = Get-RouterResumeAfter -Vendors claude
    Assert-True ($resume.resume_after_utc -eq $later.ToString('o') -and $resume.resume_after_source -eq 'refusal-reset') 'later refusal reset wins over usage reset'
    $null = Add-RouterVendorBlock -Vendor claude -ResetAtUtc ([datetimeoffset]::UtcNow.AddMinutes(20)) -Reason 'refusal'
    $resume = Get-RouterResumeAfter -Vendors claude
    Assert-True ($resume.resume_after_utc -eq $usage.resets_at_utc -and $resume.resume_after_source -eq 'usage-reset') 'later usage reset wins over refusal reset'
    $usage.used_percent = 94.9
    Write-RouterJsonAtomic -Path $cachePath -Value $usage
    $block = Add-RouterVendorBlock -Vendor claude -Reason 'refusal'
    $resume = Get-RouterResumeAfter -Vendors claude
    Assert-True ($resume.resume_after_source -eq 'recheck' -and $resume.resume_after_utc -eq $block.reset_at_utc -and $resume.resume_after_et.StartsWith('recheck after ')) 'no-reset refusal reports exact one-hour recheck'
    $null = Add-RouterVendorBlock -Vendor codex -ResetAtUtc $later -Reason 'refusal'
    $resume = Get-RouterResumeAfter -Vendors codex,claude
    Assert-True ($resume.resume_after_utc -eq $block.reset_at_utc -and $resume.resume_after_source -eq 'recheck') 'minimum vendor reset retains its constraint source'
    Assert-True ((Format-RouterResumeAfterEt -AtUtc '2026-07-01T18:00:00Z' -Source usage-reset) -ceq 'resume after Wed 2026-07-01 2:00 PM ET') 'EDT rendering uses Eastern time zone'
    Assert-True ((Format-RouterResumeAfterEt -AtUtc '2026-01-01T19:00:00Z' -Source refusal-reset) -ceq 'resume after Thu 2026-01-01 2:00 PM ET') 'EST rendering uses Eastern time zone'
    # A bench app-server snapshot is a weekly reading; the newer of it and the rollout reading wins.
    $rolloutWeekly = Get-RouterCodexUsage -Weekly
    $saved = Save-RouterCodexAppServerReading -Reading @{ used_percent=66; resets_at_utc=([datetimeoffset]::UtcNow.AddDays(3)).ToString('o'); window_minutes=10080 }
    $merged = Get-RouterCodexUsage -Weekly
    Assert-True ($merged.used_percent -eq 66 -and $merged.source_file -eq (Get-RouterCodexAppServerReadingPath) -and $merged.observed_at_utc -eq $saved.observed_at_utc) 'fresh app-server weekly reading wins over the rollout reading'
    Assert-True ($null -eq (Save-RouterCodexAppServerReading -Reading @{ used_percent=1 })) 'a snapshot without a reset time is not saved'
    $stale = Read-RouterJsonObject -Path (Get-RouterCodexAppServerReadingPath)
    $stale.observed_at_utc = ([datetimeoffset]::UtcNow.AddDays(-2)).ToString('o')
    Write-RouterJsonAtomic -Path (Get-RouterCodexAppServerReadingPath) -Value $stale
    $after = Get-RouterCodexUsage -Weekly
    Assert-True (($null -eq $rolloutWeekly -and $after.used_percent -eq 66) -or ($null -ne $rolloutWeekly -and $after.source_file -ne (Get-RouterCodexAppServerReadingPath))) 'an older app-server reading yields to a newer rollout reading'
    Assert-True ($null -eq (Get-RouterCodexUsage) -or (Get-RouterCodexUsage).source_file -ne (Get-RouterCodexAppServerReadingPath)) 'the five-hour window never uses the weekly snapshot'
    $parsed = (@{ used_percent=2; resets_at_utc='2026-10-14T00:19:43+00:00' } | ConvertTo-Json | ConvertFrom-Json -AsHashtable)
    Assert-True ((Save-RouterCodexAppServerReading -Reading $parsed).resets_at_utc -eq '2026-10-14T00:19:43.0000000+00:00') 'a reset already parsed to DateTime is saved as ISO UTC'
    Remove-Item -LiteralPath (Join-Path $state 'vendor-blocks.json') -ErrorAction SilentlyContinue
    # A blocking rollout reading is re-checked live, at most once per five minutes, and a failed check keeps it.
    $liveSessions = Join-Path $temp 'live-sessions'
    $liveFile = Join-Path $liveSessions '2026/10/10/rollout-live.jsonl'
    [IO.Directory]::CreateDirectory((Split-Path -Parent $liveFile)) | Out-Null
    $row = @{ timestamp=([datetimeoffset]::UtcNow.AddHours(-3)).ToString('o'); type='event_msg'; payload=@{ type='token_count'
        rate_limits=@{ primary=@{ used_percent=98; window_minutes=10080; resets_at=[datetimeoffset]::UtcNow.AddDays(1).ToUnixTimeSeconds() } } } }
    Set-Content -LiteralPath $liveFile -Value ($row | ConvertTo-Json -Compress -Depth 6)
    Remove-Item -LiteralPath (Get-RouterCodexLiveReadingPath) -ErrorAction SilentlyContinue
    $probeLog = Join-Path $temp 'probe.log'
    $env:FAKE_CODEX_LIMITS_LOG = $probeLog
    $env:DT_MODEL_ROUTER_CODEX_LIVE_COMMAND = Join-Path $PSScriptRoot 'fixtures/fake-codex-limits.py'
    Remove-Item Env:FAKE_CODEX_LIMITS_PERCENT -ErrorAction SilentlyContinue
    $failed = Get-RouterCodexUsage -SessionsRoot $liveSessions
    Assert-True ($failed.used_percent -eq 98 -and $failed.source_file -eq $liveFile) 'a failed live check keeps the blocking rollout reading'
    $env:FAKE_CODEX_LIMITS_PERCENT = '2'
    $live = Get-RouterCodexUsage -SessionsRoot $liveSessions
    Assert-True ($live.used_percent -eq 2 -and $live.source_file -eq (Get-RouterCodexLiveReadingPath)) 'a stale blocking rollout reading is replaced by the live reading'
    Assert-True ([datetimeoffset]$live.resets_at_utc -gt [datetimeoffset]::FromUnixTimeSeconds($row.payload.rate_limits.primary.resets_at)) 'manual reset live window has a later reset'
    $env:DT_MODEL_ROUTER_CODEX_SESSIONS = $liveSessions
    $cli = & pwsh -NoProfile -File (Join-Path $PSScriptRoot '../vendor-limits.ps1') -Vendor codex -Json | ConvertFrom-Json
    Assert-True ($cli.used_percent -eq 2 -and $cli.left_percent -eq 98 -and -not $cli.blocked -and $cli.usage -ceq '2% used / 98% left') 'manual reset CLI reports 2 used / 98 left and is not blocked'
    $pick = Resolve-RouterModel -Category routine-coding -Lane codex -Catalog (Get-CodexModelCatalog) -SkipModelCheck
    Assert-True ($pick.status -eq 'ok' -and $pick.vendor -eq 'codex') 'manual reset resolver dispatches Codex'
    $env:DT_MODEL_ROUTER_CODEX_SESSIONS = $sessions
    $env:FAKE_CODEX_LIMITS_PERCENT = '97'
    $again = Get-RouterCodexUsage -SessionsRoot $liveSessions
    Assert-True ($again.used_percent -eq 2 -and @(Get-Content -LiteralPath $probeLog).Count -eq 2) 'a fresh live reading is used without another probe'
    Assert-True ((Get-RouterCodexUsage -SessionsRoot $liveSessions -Weekly).used_percent -eq 2) 'weekly callers see the live reading too'
    $env:DT_MODEL_ROUTER_CODEX_LIVE_COMMAND = $null
    Remove-Item -LiteralPath (Get-RouterCodexLiveReadingPath)
    Assert-True ((Get-RouterCodexUsage -SessionsRoot $liveSessions).used_percent -eq 98 -and @(Get-Content -LiteralPath $probeLog).Count -eq 2) 'fixture sessions without a live command never probe the real account'
    $env:FAKE_CODEX_LIMITS_LOG = $null; $env:FAKE_CODEX_LIMITS_PERCENT = $null
    # Inference-only tokens (claude setup-token) read the rate-limit headers of a one-token call.
    $headers = [ordered]@{ 'Anthropic-Ratelimit-Unified-7d-Utilization'='0.84'; 'anthropic-ratelimit-unified-7d-reset'='1795888800'; 'anthropic-ratelimit-unified-representative-claim'='seven_day' }
    $parsed = ConvertFrom-RouterClaudeRateLimitHeaders -Headers $headers
    Assert-True ($parsed.source -ceq 'inference-headers' -and $parsed.seven_day.utilization -eq 84 -and ([datetimeoffset]$parsed.seven_day.resets_at).ToUnixTimeSeconds() -eq 1795888800 -and -not $parsed.PSObject.Properties['five_hour']) 'rate-limit headers convert fraction to percent, unix reset to ISO, absent 5h stays absent'
    $headers['anthropic-ratelimit-unified-5h-utilization'] = @('0.125'); $headers['anthropic-ratelimit-unified-5h-reset'] = '1795640400'
    $parsed = ConvertFrom-RouterClaudeRateLimitHeaders -Headers $headers
    Assert-True ($parsed.five_hour.utilization -eq 12.5 -and ([datetimeoffset]$parsed.five_hour.resets_at).ToUnixTimeSeconds() -eq 1795640400) '5-hour headers (array values) become the session window'
    $script:RouterClaudeUsageFetcher = $script:defaultClaudeFetcher
    $script:probeCalls = 0; $script:endpointCalls = 0
    $script:RouterClaudeHeaderProbe = { param($Token) $script:probeCalls++; ConvertFrom-RouterClaudeRateLimitHeaders -Headers @{ 'anthropic-ratelimit-unified-7d-utilization'='0.84'; 'anthropic-ratelimit-unified-7d-reset'=[string][datetimeoffset]::UtcNow.AddDays(3).ToUnixTimeSeconds() } }
    function Invoke-RestMethod { $script:endpointCalls++; [pscustomobject]@{ seven_day=[pscustomobject]@{ utilization=40; resets_at=[datetimeoffset]::UtcNow.AddDays(3).ToString('o') }; five_hour=[pscustomobject]@{ utilization=5; resets_at=[datetimeoffset]::UtcNow.AddHours(1).ToString('o') } } }
    try {
        $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS = $credentialsPath
        Write-RouterJsonAtomic -Path $credentialsPath -Value ([pscustomobject]@{ claudeAiOauth=[pscustomobject]@{ accessToken='fixture-token-never-cache'; expiresAt=[datetimeoffset]::UtcNow.AddHours(1).ToUnixTimeMilliseconds(); scopes=@('user:inference') } })
        Remove-Item -LiteralPath $cachePath -Force -ErrorAction SilentlyContinue
        $usage = Get-RouterClaudeUsage
        Assert-True ($script:probeCalls -eq 1 -and $script:endpointCalls -eq 0 -and $usage.used_percent -eq 84 -and $usage.source -ceq 'inference-headers' -and $null -eq $usage.session_percent) 'inference-only token reads the header probe, never the usage endpoint'
        $again = Get-RouterClaudeUsage
        $weekly = Get-RouterCachedWeeklyUsage -Vendor claude
        Assert-True ($script:probeCalls -eq 1 -and $again.source -ceq 'inference-headers' -and $weekly.used_percent -eq 84) 'header-probe reading is a valid cache for both readers'
        Write-RouterJsonAtomic -Path $credentialsPath -Value ([pscustomobject]@{ claudeAiOauth=[pscustomobject]@{ accessToken='fixture-token-never-cache'; expiresAt=[datetimeoffset]::UtcNow.AddHours(1).ToUnixTimeMilliseconds(); scopes=@('user:inference','user:profile') } })
        Remove-Item -LiteralPath $cachePath -Force
        $usage = Get-RouterClaudeUsage
        Assert-True ($script:probeCalls -eq 1 -and $script:endpointCalls -eq 1 -and $usage.used_percent -eq 40 -and $usage.session_percent -eq 5 -and $usage.source -ceq 'oauth-usage') 'profile-scope token keeps the usage endpoint'
    } finally { Remove-Item Function:\Invoke-RestMethod -ErrorAction SilentlyContinue; $script:RouterClaudeHeaderProbe = $script:defaultClaudeProbe; $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS = $priorClaudeCredentials }
    $env:DT_MODEL_ROUTER_CODEX_LIVE_COMMAND = Join-Path $PSScriptRoot 'fixtures/fake-codex-limits.py'
    $refreshOut = & pwsh -NoProfile -Command "`$env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS='$(Join-Path $temp 'missing-credentials.json')'; & '$(Join-Path $PSScriptRoot '../refresh-claude-usage.ps1')' -Json; exit `$LASTEXITCODE" 2>&1
    $env:DT_MODEL_ROUTER_CODEX_LIVE_COMMAND = $null
    Assert-True ($LASTEXITCODE -eq 1 -and (($refreshOut | Select-Object -Last 1) | ConvertFrom-Json).fresh -eq $false) 'timed refresh exits 1 when it gets no fresh reading'
    Assert-True ((Format-RouterUsageText -Usage ([pscustomobject]@{ used_percent=98 })) -ceq '98% used / 2% left' -and
        (Format-RouterUsageText -Usage ([pscustomobject]@{ used_percent=104.25 })) -ceq '104.3% used / 0% left' -and
        $null -eq (Format-RouterUsageText -Usage $null)) 'usage text reads used and left, never negative'
    Write-Output "SUMMARY: $script:passed passed"
} finally { $env:DT_MODEL_ROUTER_CLAUDE_CREDENTIALS = $priorClaudeCredentials; Exit-RouterTestCodexHome $fixtureCodexHome;
    $env:DT_MODEL_ROUTER_STATE = $priorState
    $env:DT_MODEL_ROUTER_CODEX_SESSIONS = $priorSessions
    $env:DT_MODEL_ROUTER_ALERT_TRANSPORT = $priorTransport
    Remove-Item -LiteralPath $temp -Recurse -Force
}
