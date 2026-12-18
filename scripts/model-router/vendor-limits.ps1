param(
    [Alias('Vendor')][ValidateSet('codex','claude')][string]$RouterLimitsCliVendor,
    [Alias('Json')][switch]$RouterLimitsCliJson,
    [Alias('Weekly')][switch]$RouterLimitsCliWeekly,
    [Alias('RecordBlock')][switch]$RouterLimitsCliRecordBlock,
    [Alias('ResetAtUtc')][datetimeoffset]$RouterLimitsCliResetAtUtc,
    [Alias('Reason')][string]$RouterLimitsCliReason
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'router-common.ps1')
. (Join-Path $PSScriptRoot 'router-credentials.ps1')
. (Join-Path $PSScriptRoot 'quota-history.ps1')
$script:RouterQuotaHistoryStatus = 'no_observation'

function Format-RouterUsageMessage {
    param([string]$Vendor, [AllowNull()][object]$Usage)
    $text = Format-RouterUsageText -Usage $Usage
    if (-not $text) { $text = 'unknown% used / unknown% left' }
    if ($null -ne $Usage -and $Usage.resets_at_utc) {
        $et = [TimeZoneInfo]::ConvertTime([datetimeoffset]$Usage.resets_at_utc, [TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time'))
        $text += ', resets ' + $et.ToString('MMM d h:mm tt', [Globalization.CultureInfo]::InvariantCulture) + ' ET'
    }
    return "${Vendor}: $text"
}

# The weekly-usage guard blocks a vendor at 95%. Codex runs further for cheap categories so
# Claude quota is not spent on their fallback: mechanical (incl. extraction) to 99%, code-review
# to 98% (Danny, 2026-12-08). On Danny's explicit approval the guard rises to 100% for a vendor two
# ways: the shared override file <state>/guard-override.json (written by guard-override.ps1; every
# session, director, coordinator and builder on the host reads it until it expires, Danny 2026-12-18),
# or DT_ROUTER_GUARD_OVERRIDE (comma-separated vendors, this process and its children only). Recorded
# refusal blocks still apply, so a vendor runs until it actually refuses at 100%.
function Get-RouterGuardOverrideVendors {
    $vendors = @(([string]$env:DT_ROUTER_GUARD_OVERRIDE).Split(',') | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
    try {
        $path = Join-Path (Get-RouterStatePath) 'guard-override.json'
        if (Test-Path -LiteralPath $path) {
            $now = [datetimeoffset]::UtcNow
            foreach ($grant in @((Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).grants)) {
                if ($grant -and $grant.vendor -and $grant.expires_at_utc -and [datetimeoffset]$grant.expires_at_utc -gt $now) { $vendors += ([string]$grant.vendor).ToLowerInvariant() }
            }
        }
    } catch { }
    return @($vendors | Select-Object -Unique)
}
function Get-RouterGuardPercent {
    param([Parameter(Mandatory)][string]$Vendor, [string]$Category)
    if ((Get-RouterGuardOverrideVendors) -contains $Vendor.ToLowerInvariant()) { return 100 }
    if ($Vendor -ieq 'codex') {
        if ($Category -ieq 'mechanical') { return 99 }
        if ($Category -ieq 'code-review') { return 98 }
    }
    return 95
}
if (-not (Get-Variable RouterClaudeCredentialProvider -Scope Script -ErrorAction SilentlyContinue)) {
    $script:RouterClaudeCredentialProvider = { Get-RouterClaudeCredential }
}

# Injectable diagnosis I/O; each call is bounded and tests replace all three seams.
if (-not (Get-Variable RouterDiagnosisHttp -Scope Script -ErrorAction SilentlyContinue)) {
    $script:RouterDiagnosisHttp = { param([string]$Uri) Invoke-RestMethod -Uri $Uri -TimeoutSec 5 }
}
if (-not (Get-Variable RouterDiagnosisDns -Scope Script -ErrorAction SilentlyContinue)) {
    $script:RouterDiagnosisDns = { param([string]$ApiHost) Test-RouterDns -ApiHost $ApiHost }
}
if (-not (Get-Variable RouterDiagnosisClock -Scope Script -ErrorAction SilentlyContinue)) {
    $script:RouterDiagnosisClock = { [datetimeoffset]::UtcNow }
}

# Claude usage sources. A token with user:profile scope reads the usage endpoint (the one /usage
# uses). An inference-only token (claude setup-token, CT202 since 2026-11-24) cannot, so the router
# sends a one-token Haiku request and reads the anthropic-ratelimit-unified-{5h,7d}-* response headers
# Claude Code itself reads. Both are converted to the usage endpoint's shape (percent 0-100, ISO reset).
$script:RouterClaudeProbeModel = 'claude-haiku-5-5'
function ConvertFrom-RouterClaudeRateLimitHeaders {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Headers)
    $get = { param($Name) foreach ($key in $Headers.Keys) { if ([string]$key -ieq $Name) { return [string](@($Headers[$key])[0]) } }; return $null }
    $result = [ordered]@{ source = 'inference-headers' }
    $pairs = [Collections.Generic.List[object]]::new()
    $pairs.Add(@('seven_day','7d')); $pairs.Add(@('five_hour','5h'))
    foreach ($key in $Headers.Keys) {
        if ([string]$key -match '^anthropic-ratelimit-unified-(.+)-(utilization|reset)$' -and $Matches[1] -notin @('7d','5h')) {
            $slug = $Matches[1]
            if (-not @($pairs | Where-Object { $_[1] -eq $slug }).Count) { $pairs.Add(@($slug,$slug)) }
        }
    }
    foreach ($pair in $pairs) {
        $util = & $get "anthropic-ratelimit-unified-$($pair[1])-utilization"
        $reset = & $get "anthropic-ratelimit-unified-$($pair[1])-reset"
        if ([string]::IsNullOrWhiteSpace($util) -and [string]::IsNullOrWhiteSpace($reset)) { continue }
        $window = [ordered]@{ utilization = $null; resets_at = $null; vendor_window = $pair[1] }
        if (-not [string]::IsNullOrWhiteSpace($util)) {
            $fraction = [double]::Parse($util, [Globalization.CultureInfo]::InvariantCulture)
            $window.utilization = [Math]::Round($fraction * 100.0, 4)
        }
        if (-not [string]::IsNullOrWhiteSpace($reset)) {
            $window.resets_at = [datetimeoffset]::FromUnixTimeSeconds([long][double]::Parse($reset, [Globalization.CultureInfo]::InvariantCulture)).ToString('o')
        }
        $result[$pair[0]] = [pscustomobject]$window
    }
    return [pscustomobject]$result
}
if (-not (Get-Variable -Name RouterClaudeHeaderProbe -Scope Script -ErrorAction SilentlyContinue)) {
    $script:RouterClaudeHeaderProbe = {
        param([string]$Token)
        $body = @{ model = $script:RouterClaudeProbeModel; max_tokens = 1
            system = @(@{ type = 'text'; text = "You are Claude Code, Anthropic's official CLI for Claude." })
            messages = @(@{ role = 'user'; content = 'ok' }) } | ConvertTo-Json -Depth 5 -Compress
        $response = Invoke-WebRequest -Uri 'https://api.anthropic.com/v1/messages' -Method Post -TimeoutSec 20 -SkipHttpErrorCheck -ContentType 'application/json' -Body $body -Headers @{
            Authorization = "Bearer $Token"; 'anthropic-version' = '2023-06-01'
            'anthropic-beta' = 'oauth-2025-04-20,claude-code-20250219'; 'x-app' = 'cli'; 'User-Agent' = 'claude-cli/model-router (external, cli)'
        }
        # A 429 at the limit still carries the headers; the reading is valid either way.
        if ([int]$response.StatusCode -ne 200 -and [int]$response.StatusCode -ne 429) { throw "CLAUDE_PROBE_HTTP_$([int]$response.StatusCode)" }
        return ConvertFrom-RouterClaudeRateLimitHeaders -Headers $response.Headers
    }
}
if (-not (Get-Variable -Name RouterClaudeUsageFetcher -Scope Script -ErrorAction SilentlyContinue)) {
    $script:RouterClaudeUsageFetcher = {
        param([string]$Token, [string[]]$Scopes)
        if (@($Scopes) -notcontains 'user:profile') { return & $script:RouterClaudeHeaderProbe $Token }
        Invoke-RestMethod -Uri 'https://api.anthropic.com/api/oauth/usage' -Method Get -TimeoutSec 5 -Headers @{
            Authorization="Bearer $Token"; 'anthropic-beta'='oauth-2025-04-20'
        }
    }
}
$script:RouterClaudeUsageSources = @('oauth-usage', 'inference-headers')

function Get-RouterCachedWeeklyUsage {
    param([ValidateSet('codex','claude')][string]$Vendor)
    if ($env:DT_ROUTER_TEST_FAKE_CLI_ROOT) { return $null }
    if ($Vendor -eq 'codex') { return Get-RouterCodexUsage -Weekly }
    try {
        $reading = Read-RouterJsonObject -Path (Join-Path (Get-RouterStatePath) 'claude-usage.json')
        if (-not $reading -or $script:RouterClaudeUsageSources -cnotcontains [string]$reading.source -or
            $reading.credential_locator_identity -cne (Get-RouterClaudeCredentialIdentity) -or
            $null -eq $reading.used_percent -or -not [double]::IsFinite([double]$reading.used_percent)) { return $null }
        $null = [datetimeoffset]$reading.observed_at_utc
        if ([datetimeoffset]$reading.resets_at_utc -le [datetimeoffset]::UtcNow) { $reading.used_percent = 0.0 }
        return $reading
    } catch { return $null }
}

function Get-RouterClaudeUsage {
    if ($env:DT_ROUTER_TEST_FAKE_CLI_ROOT) { return $null }
    $cached = $null
    try {
        $path = Join-Path (Get-RouterStateDir) 'claude-usage.json'
        $identity = Get-RouterClaudeCredentialIdentity
        $cached = Read-RouterJsonObject -Path $path
        $now = [datetimeoffset]::UtcNow
        if ($null -ne $cached) {
            try {
                if (-not $cached.PSObject.Properties['credential_locator_identity'] -or $cached.credential_locator_identity -cne $identity) {
                    throw 'CLAUDE_CACHE_SOURCE_CHANGED'
                }
                $cached = [pscustomobject]@{
                    used_percent=[double]$cached.used_percent
                    resets_at_utc=([datetimeoffset]$cached.resets_at_utc).ToUniversalTime().ToString('o')
                    observed_at_utc=([datetimeoffset]$cached.observed_at_utc).ToUniversalTime().ToString('o')
                    session_percent=$(if ($cached.PSObject.Properties['session_percent'] -and $null -ne $cached.session_percent) { [double]$cached.session_percent } else { $null })
                    session_resets_at_utc=$(if ($cached.PSObject.Properties['session_resets_at_utc'] -and $null -ne $cached.session_resets_at_utc) { ([datetimeoffset]$cached.session_resets_at_utc).ToUniversalTime().ToString('o') } else { $null })
                    source=$(if ($cached.PSObject.Properties['source'] -and $script:RouterClaudeUsageSources -ccontains [string]$cached.source) { [string]$cached.source } else { 'oauth-usage' })
                    credential_locator_identity=$identity
                }
                if (-not [double]::IsFinite($cached.used_percent)) { throw 'CLAUDE_CACHE_PERCENT' }
                if ([datetimeoffset]$cached.resets_at_utc -le $now) { $cached.used_percent = 0.0 }
                if (($now - [datetimeoffset]$cached.observed_at_utc).TotalMinutes -lt 5) { return $cached }
            } catch { $cached = $null }
        }
        $credential = & $script:RouterClaudeCredentialProvider
        if ($credential.status -ne 'available') {
            # Token expiry cannot undo an observed quota ceiling before its reset.
            # Keep the original observation age; this is not a successful refresh.
            if ($credential.status -eq 'expired' -and $null -ne $cached -and
                $cached.used_percent -ge (Get-RouterGuardPercent -Vendor claude) -and [datetimeoffset]$cached.resets_at_utc -gt $now) {
                return $cached
            }
            return $null
        }
        $scopes = @(if ($credential.PSObject.Properties['scopes']) { $credential.scopes })
        $response = & $script:RouterClaudeUsageFetcher ([string]$credential.token) $scopes
        $historySource = if ($null -ne $response -and $response.PSObject.Properties['source']) { [string]$response.source } else { 'oauth-usage' }
        Save-RouterQuotaObservation -Vendor claude -Source $historySource -Data $response
        if ($null -eq $response -or -not $response.PSObject.Properties['seven_day'] -or $null -eq $response.seven_day -or
            -not $response.seven_day.PSObject.Properties['utilization'] -or $null -eq $response.seven_day.utilization -or
            -not $response.seven_day.PSObject.Properties['resets_at']) { throw 'CLAUDE_USAGE_SHAPE' }
        $used = [double]$response.seven_day.utilization
        if (-not [double]::IsFinite($used)) { throw 'CLAUDE_USAGE_PERCENT' }
        $reset = ([datetimeoffset]$response.seven_day.resets_at).ToUniversalTime()
        $session = $null; $sessionReset = $null
        if ($response.PSObject.Properties['five_hour'] -and $null -ne $response.five_hour) {
            if ($response.five_hour.PSObject.Properties['utilization'] -and $null -ne $response.five_hour.utilization) {
                $session = [double]$response.five_hour.utilization
                if (-not [double]::IsFinite($session)) { throw 'CLAUDE_SESSION_PERCENT' }
            }
            if ($response.five_hour.PSObject.Properties['resets_at'] -and $null -ne $response.five_hour.resets_at) {
                $sessionReset = ([datetimeoffset]$response.five_hour.resets_at).ToUniversalTime().ToString('o')
            }
        }
        $reading = [pscustomobject]@{ used_percent=$used; resets_at_utc=$reset.ToString('o'); observed_at_utc=[datetimeoffset]::UtcNow.ToString('o'); session_percent=$session; session_resets_at_utc=$sessionReset; source=$(if ($response.PSObject.Properties['source'] -and $script:RouterClaudeUsageSources -ccontains [string]$response.source) { [string]$response.source } else { 'oauth-usage' }); credential_locator_identity=$identity }
        Write-RouterJsonAtomic -Path $path -Value $reading
        if ($reset -le [datetimeoffset]::UtcNow) { $reading.used_percent = 0.0 }
        return $reading
    } catch {
        try {
            if ($null -ne $cached -and [datetimeoffset]$cached.resets_at_utc -le [datetimeoffset]::UtcNow) { $cached.used_percent = 0.0 }
            return $cached
        } catch { return $null }
    }
}

function Get-RouterCodexAppServerReadingPath {
    return Join-Path (Join-Path (Get-RouterStateDir) 'readings') 'codex-appserver.json'
}

function Save-RouterCodexAppServerReading {
    # The bench's ephemeral app-server turns write no rollout file; their rate-limit snapshot is
    # persisted here so Get-RouterCodexUsage sees a fresh weekly reading during a comparison.
    param([Parameter(Mandatory)][hashtable]$Reading)
    if (-not $Reading.ContainsKey('used_percent') -or -not $Reading.ContainsKey('resets_at_utc') -or $null -eq $Reading.used_percent -or -not $Reading.resets_at_utc) { return $null }
    # The runner's JSON round trip may already have parsed the reset into a DateTime; keep the ISO UTC shape.
    $value = [pscustomobject]@{ used_percent=[double]$Reading.used_percent
        resets_at_utc=([datetimeoffset]$Reading.resets_at_utc).ToUniversalTime().ToString('o')
        observed_at_utc=([datetimeoffset]::UtcNow).ToString('o'); source='codex-app-server' }
    Save-RouterQuotaObservation -Vendor codex -Source 'codex-bench-weekly' -Data $Reading -ObservedAtUtc $value.observed_at_utc
    $path = Get-RouterCodexAppServerReadingPath
    $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path)
    Write-RouterJsonAtomic -Path $path -Value $value
    return $value
}

function Format-RouterUsageText {
    # "X% used / Y% left" for any usage reading; left never goes below zero.
    param($Usage)
    if ($null -eq $Usage -or $null -eq $Usage.used_percent) { return $null }
    $used = [double][Math]::Round([decimal]$Usage.used_percent, 1, [MidpointRounding]::AwayFromZero)
    return ('{0:0.#}% used / {1:0.#}% left' -f $used, [Math]::Max(0.0, 100.0 - $used))
}

function Get-RouterCodexLiveUsage {
    # Asks the Codex app server for the account's current limits (account/rateLimits/read). No model
    # turn runs, so this spends no usage. Session logs only refresh when Codex runs, so a reset (or a
    # reset credit) stays invisible to them while the guard itself keeps Codex from running.
    param([int]$TimeoutMs = 20000)
    if ($env:DT_ROUTER_TEST_FAKE_CLI_ROOT) { return $null }
    $command = if ($env:DT_MODEL_ROUTER_CODEX_LIVE_COMMAND) { $env:DT_MODEL_ROUTER_CODEX_LIVE_COMMAND }
        else { $found = Get-Command codex -CommandType Application -ErrorAction SilentlyContinue | Where-Object { -not $IsWindows -or $_.Source -match '\.(cmd|exe)$' } | Select-Object -First 1; if ($found) { $found.Source } else { $null } }
    if (-not $command) { return $null }
    $info = [Diagnostics.ProcessStartInfo]::new()
    if ($command -match '\.py$') { $info.FileName = (Get-Command python, python3 -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source; $info.ArgumentList.Add('-I'); $info.ArgumentList.Add($command) }
    else { $info.FileName = $command }
    $info.ArgumentList.Add('app-server')
    $info.RedirectStandardInput = $true; $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true
    $process = $null
    try {
        $process = [Diagnostics.Process]::Start($info)
        $null = $process.StandardError.ReadToEndAsync()
        $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
        $readReply = {
            param([int]$Id)
            while ($true) {
                $left = [int]($deadline - [DateTime]::UtcNow).TotalMilliseconds
                if ($left -le 0) { return $null }
                $task = $process.StandardOutput.ReadLineAsync()
                if (-not $task.Wait($left)) { return $null }
                if ($null -eq $task.Result) { return $null }
                try { $message = $task.Result | ConvertFrom-Json -Depth 20 } catch { continue }
                if ($message.PSObject.Properties['id'] -and $message.id -eq $Id) { return $message }
            }
        }
        $process.StandardInput.WriteLine((@{ id=1; method='initialize'; params=@{ clientInfo=@{ name='dt_router_limits'; version='1' } } } | ConvertTo-Json -Compress -Depth 5))
        $process.StandardInput.Flush()
        if ($null -eq (& $readReply 1)) { return $null }
        $process.StandardInput.WriteLine('{"method":"initialized"}')
        $process.StandardInput.WriteLine('{"id":2,"method":"account/rateLimits/read","params":{}}')
        $process.StandardInput.Flush()
        $reply = & $readReply 2
        if ($null -eq $reply -or -not $reply.PSObject.Properties['result']) { return $null }
        Save-RouterQuotaObservation -Vendor codex -Source 'codex-account-limits' -Data $reply.result
        if (-not $reply.result.PSObject.Properties['rateLimits'] -or $null -eq $reply.result.rateLimits) { return $null }
        $limits = $reply.result.rateLimits
        $window = $null; $weekly = $null
        foreach ($name in @('primary', 'secondary')) {
            $candidate = $limits.PSObject.Properties[$name]
            if (-not $candidate -or $null -eq $candidate.Value -or $null -eq $candidate.Value.usedPercent -or $null -eq $candidate.Value.resetsAt) { continue }
            if ($null -eq $window -or [double]$candidate.Value.usedPercent -gt [double]$window.usedPercent) { $window = $candidate.Value }
            if ($candidate.Value.PSObject.Properties['windowDurationMins'] -and $candidate.Value.windowDurationMins -eq 10080) { $weekly = $candidate.Value }
        }
        if ($null -eq $window) { return $null }
        if ($null -ne $weekly) {
            # Already captured the complete account reply. Do not create a second observation
            # with a different collection timestamp for the same weekly counter.
            $weeklyPath = Get-RouterCodexAppServerReadingPath
            $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $weeklyPath)
            Write-RouterJsonAtomic -Path $weeklyPath -Value ([pscustomobject]@{ used_percent=[double]$weekly.usedPercent; resets_at_utc=[datetimeoffset]::FromUnixTimeSeconds([long]$weekly.resetsAt).ToString('o'); observed_at_utc=[datetimeoffset]::UtcNow.ToString('o'); source='codex-app-server' })
        }
        # The fullest window decides blocking for every caller, so it is saved apart from the weekly snapshot.
        $value = [pscustomobject]@{ used_percent=[double]$window.usedPercent
            resets_at_utc=[datetimeoffset]::FromUnixTimeSeconds([long]$window.resetsAt).ToString('o')
            observed_at_utc=([datetimeoffset]::UtcNow).ToString('o'); source='codex-live' }
        $path = Get-RouterCodexLiveReadingPath
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path)
        Write-RouterJsonAtomic -Path $path -Value $value
        return Read-RouterCodexSavedReading -Path $path
    } catch { return $null }
    finally { if ($null -ne $process) { try { if (-not $process.HasExited) { $process.Kill($true) } } catch { }; $process.Dispose() } }
}

function Get-RouterCodexLiveReadingPath {
    return Join-Path (Join-Path (Get-RouterStateDir) 'readings') 'codex-live.json'
}

function Read-RouterCodexSavedReading {
    param([Parameter(Mandatory)][string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        $candidate = Read-RouterJsonObject -Path $Path
        if (-not ($candidate -and $candidate.PSObject.Properties['used_percent'] -and $candidate.PSObject.Properties['observed_at_utc'] -and $candidate.PSObject.Properties['resets_at_utc'])) { return $null }
        # Read-RouterJsonObject parses ISO strings into DateTime; restore the router's ISO UTC shape.
        $saved = [pscustomobject]@{ used_percent=[double]$candidate.used_percent
            resets_at_utc=([datetimeoffset]$candidate.resets_at_utc).ToUniversalTime().ToString('o')
            observed_at_utc=([datetimeoffset]$candidate.observed_at_utc).ToUniversalTime().ToString('o'); source_file=$Path }
        if ([datetimeoffset]$saved.resets_at_utc -le [datetimeoffset]::UtcNow) { $saved.used_percent = 0.0 }
        return $saved
    } catch { return $null }
}

function Get-RouterCodexUsage {
    param([string]$SessionsRoot, [switch]$Weekly)
    if ($env:DT_ROUTER_TEST_FAKE_CLI_ROOT) { return $null }
    # Weekly callers must never consume the saved fullest window: it may be a session window.
    $readings = @(Get-RouterCodexRolloutUsage -SessionsRoot $SessionsRoot -Weekly:$Weekly
        if ($Weekly) { Read-RouterCodexSavedReading -Path (Get-RouterCodexAppServerReadingPath) }
        else { Read-RouterCodexSavedReading -Path (Get-RouterCodexLiveReadingPath) }) | Where-Object { $null -ne $_ }
    $best = $readings | Sort-Object { [datetimeoffset]$_.observed_at_utc } -Descending | Select-Object -First 1
    # Session logs refresh only when Codex runs, which the guard prevents, so a blocking reading over five
    # minutes old is re-checked live. Tests that point at fixture sessions never reach the real account
    # unless they name a live command.
    $liveAllowed = $env:DT_MODEL_ROUTER_CODEX_LIVE_COMMAND -or -not ($SessionsRoot -or $env:DT_MODEL_ROUTER_CODEX_SESSIONS)
    if ($liveAllowed -and $null -ne $best -and $best.used_percent -ge (Get-RouterGuardPercent -Vendor codex) -and
        [datetimeoffset]$best.resets_at_utc -gt [datetimeoffset]::UtcNow -and
        [datetimeoffset]$best.observed_at_utc -lt [datetimeoffset]::UtcNow.AddMinutes(-5)) {
        $live = Get-RouterCodexLiveUsage
        if ($null -ne $live) {
            if (-not $Weekly) { return $live }
            $weeklyLive = Read-RouterCodexSavedReading -Path (Get-RouterCodexAppServerReadingPath)
            if ($null -ne $weeklyLive -and [datetimeoffset]$weeklyLive.observed_at_utc -gt [datetimeoffset]$best.observed_at_utc) { return $weeklyLive }
        }
    }
    return $best
}

function Get-RouterCodexRolloutUsage {
    param([string]$SessionsRoot, [switch]$Weekly)
    if (-not $SessionsRoot) {
        $SessionsRoot = if ($env:DT_MODEL_ROUTER_CODEX_SESSIONS) { $env:DT_MODEL_ROUTER_CODEX_SESSIONS }
            elseif ($env:CODEX_HOME) { Join-Path $env:CODEX_HOME 'sessions' }
            else { Join-Path (Join-Path $HOME '.codex') 'sessions' }
    }
    if (-not (Test-Path -LiteralPath $SessionsRoot -PathType Container)) { return $null }
    $files = [System.Collections.Generic.List[IO.FileInfo]]::new()
    foreach ($year in @(Get-ChildItem -LiteralPath $SessionsRoot -Directory | Sort-Object Name -Descending)) {
        foreach ($month in @(Get-ChildItem -LiteralPath $year.FullName -Directory | Sort-Object Name -Descending)) {
            foreach ($day in @(Get-ChildItem -LiteralPath $month.FullName -Directory | Sort-Object Name -Descending)) {
                foreach ($file in @(Get-ChildItem -LiteralPath $day.FullName -File -Filter '*.jsonl')) { $files.Add($file) }
                if ($files.Count -ge 3) { break }
            }
            if ($files.Count -ge 3) { break }
        }
        if ($files.Count -ge 3) { break }
    }
    foreach ($file in @($files | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 3)) {
        $stream = $null; $reader = $null
        try {
            $stream = [IO.FileStream]::new($file.FullName,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
            $reader = [IO.StreamReader]::new($stream)
            $last = $null; $historyLast = $null
            while ($null -ne ($line = $reader.ReadLine())) {
                try { $row = $line | ConvertFrom-Json -Depth 20 -DateKind String } catch { continue }
                if ($null -eq $row -or -not $row.PSObject.Properties['type'] -or $row.type -ne 'event_msg' -or
                    -not $row.PSObject.Properties['payload'] -or $null -eq $row.payload -or
                    -not $row.payload.PSObject.Properties['type'] -or $row.payload.type -ne 'token_count' -or
                    -not $row.PSObject.Properties['timestamp']) { continue }
                if (-not $row.payload.PSObject.Properties['rate_limits'] -or $null -eq $row.payload.rate_limits) { continue }
                $historyLast = $row
                $primary = $row.payload.rate_limits.PSObject.Properties['primary']
                if ($Weekly) {
                    $primary = $null
                    foreach ($window in @('primary', 'secondary')) {
                        $candidate = $row.payload.rate_limits.PSObject.Properties[$window]
                        if ($candidate -and $null -ne $candidate.Value -and
                            $candidate.Value.PSObject.Properties['window_minutes'] -and $candidate.Value.window_minutes -eq 10080) {
                            $primary = $candidate
                            break
                        }
                    }
                    if (-not $primary) { continue }
                }
                if (-not $primary -or $null -eq $primary.Value -or -not $primary.Value.PSObject.Properties['used_percent'] -or -not $primary.Value.PSObject.Properties['resets_at']) { continue }
                try {
                    $reset = [datetimeoffset]::FromUnixTimeSeconds([long]$primary.Value.resets_at)
                    $observed = [datetimeoffset]::Parse([string]$row.timestamp).ToUniversalTime()
                    $used = [double]$primary.Value.used_percent
                } catch { continue }
                $last = [pscustomobject]@{ used_percent=$used; resets_at_utc=$reset.ToString('o'); observed_at_utc=$observed.ToString('o'); source_file=$file.FullName }
            }
            if ($null -ne $historyLast) {
                Save-RouterQuotaObservation -Vendor codex -Source 'codex-rollout' -Data @{ rateLimits=$historyLast.payload.rate_limits } -ObservedAtUtc ([string]$historyLast.timestamp) -Provenance cache
            }
            if ($null -ne $last) {
                if ([datetimeoffset]$last.resets_at_utc -le [datetimeoffset]::UtcNow) { $last.used_percent = 0.0 }
                return $last
            }
        } catch [IO.IOException], [UnauthorizedAccessException] { continue }
        finally { if ($null -ne $reader) { $reader.Dispose() } elseif ($null -ne $stream) { $stream.Dispose() } }
    }
    return $null
}

function Add-RouterVendorBlock {
    param([Parameter(Mandatory)][ValidateSet('codex','claude')][string]$Vendor, [datetimeoffset]$ResetAtUtc, [string]$Reason,
        [string]$Component, [AllowNull()][string]$IncidentId)
    $now = [datetimeoffset](& $script:RouterDiagnosisClock)
    $source = if ($PSBoundParameters.ContainsKey('ResetAtUtc')) { 'refusal-reset' } else { 'recheck' }
    if ($source -eq 'recheck') { $ResetAtUtc = $now.AddHours(1) }
    $path = Join-Path (Get-RouterStateDir) 'vendor-blocks.json'
    $entries = @(Read-RouterJsonArray -Path $path | Where-Object {
        $isIncident = $_.PSObject.Properties['reason'] -and $_.reason -eq 'vendor_incident'
        $live = $isIncident -or ($_.PSObject.Properties['reset_at_utc'] -and [datetimeoffset]$_.reset_at_utc -gt $now)
        $replace = $_.vendor -eq $Vendor -and $(if ($Reason -eq 'vendor_incident') {
            $isIncident -and $_.component -ceq $Component
        } else { -not $isIncident })
        $live -and -not $replace
    })
    $block = if ($Reason -eq 'vendor_incident') {
        if (-not $Component) { throw 'INCIDENT_COMPONENT_REQUIRED' }
        [pscustomobject]@{ vendor=$Vendor; blocked_at_utc=$now.ToString('o'); reason='vendor_incident'; component=$Component; incident_id=$IncidentId }
    } else {
        [pscustomobject]@{ vendor=$Vendor; blocked_at_utc=$now.ToString('o'); reset_at_utc=$ResetAtUtc.ToUniversalTime().ToString('o'); reason=$Reason; resume_after_source=$source }
    }
    $entries += $block
    $temp = Join-Path (Split-Path -Parent $path) ('.vendor-blocks-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject @($entries) -Depth 5), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temp,$path,$true)
    } finally { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } }
    return $block
}

function Test-RouterLimitRefusal {
    param([Parameter(Mandatory)][ValidateSet('codex','claude')][string]$Vendor, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $errorText = $Text
    $resetText = $Text
    if ($Vendor -eq 'codex') {
        $lines = @([regex]::Matches($Text, '(?im)^\s*(?:ERROR:\s*|rate_limit_exceeded\b[^\r\n]*)([^\r\n]*)') | ForEach-Object Value)
        $errorText = if ($lines.Count) { $lines[-1] } else { '' }
        $resetText = $errorText
        if (-not $errorText) {
            try {
                $event = $Text.Trim() | ConvertFrom-Json -ErrorAction Stop
                if ($event.PSObject.Properties['error']) { $errorText = ConvertTo-Json -InputObject $event.error -Compress -Depth 8; $resetText = $Text }
                elseif ($event.PSObject.Properties['type'] -and $event.type -eq 'error' -and $event.PSObject.Properties['message']) { $errorText = [string]$event.message; $resetText = $Text }
            } catch { }
        }
    }
    # Vendor phrasing (Codex CLI prints "You've hit your usage limit"); identifiers such as test_rate_limit_exceeded_x do not count.
    $refused = $errorText -match '(?i)(?:usage limit (?:reached|exceeded)|you(?:[''\u2019]ve| have) (?:hit|reached) your (?:usage )?limit|\b\d+-hour limit reached|weekly limit reached|rate limit (?:reached|exceeded)|would exceed the rate limit|(?<![A-Za-z0-9_])rate_limit_(?:exceeded|error)(?![A-Za-z0-9_])|quota exceeded|too many requests|workspace is out of credits|hit your spend cap|Claude AI usage limit reached)'
    $reset = $null
    if ($refused) {
        $time = [regex]::Match($resetText, '(?im)(?:resets?_at|resets? at|try again at|available again at|Claude AI usage limit reached\|)["'']?\s*[=:]?\s*["'']?([0-9]{10}|[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}(?::[0-9]{2})?(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:?[0-9]{2})?)')
        if ($time.Success) {
            $value = $time.Groups[1].Value.Trim().TrimEnd('.',',',';')
            $parsed = [datetimeoffset]::MinValue
            if ([datetimeoffset]::TryParse($value, [ref]$parsed)) { $reset = $parsed.ToUniversalTime().ToString('o') }
            elseif ($value -match '^\d{10}$') { $reset = [datetimeoffset]::FromUnixTimeSeconds([long]$value).ToString('o') }
        }
        if (-not $reset) {
            # Codex CLI wording: "Try again at Oct 2nd, 2026 3:04 PM." or "Try again at 3:04 PM." (local time).
            $english = [regex]::Match($resetText, '(?i)try again at\s+(?:([A-Z][a-z]{2,8})\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(\d{4})\s+)?(\d{1,2}:\d{2}\s*[AP]M)')
            if ($english.Success) {
                $clock = [datetime]::MinValue
                $culture = [Globalization.CultureInfo]::InvariantCulture
                if ($english.Groups[1].Success) {
                    $text = '{0} {1} {2} {3}' -f $english.Groups[1].Value, $english.Groups[2].Value, $english.Groups[3].Value, ($english.Groups[4].Value -replace '\s+', ' ')
                    if ([datetime]::TryParse($text, $culture, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$clock)) { $reset = ([datetimeoffset]$clock).ToUniversalTime().ToString('o') }
                } elseif ([datetime]::TryParse(($english.Groups[4].Value -replace '\s+', ' '), $culture, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$clock)) {
                    $localNow = ([datetimeoffset](& $script:RouterDiagnosisClock)).LocalDateTime
                    $at = $localNow.Date.Add($clock.TimeOfDay)
                    if ($at -le $localNow) { $at = $at.AddDays(1) }
                    $reset = ([datetimeoffset]$at).ToUniversalTime().ToString('o')
                }
            }
        }
        $relative = [regex]::Match($errorText, '(?i)try again in\s+((?:\d+\s+(?:days?|hours?|minutes?)[,\s]*(?:and\s+)?)+)')
        if (-not $reset -and $relative.Success) {
            # Codex leaves out zero parts ("4 days 2 hours", "45 minutes"); sum whatever parts are present.
            $at = [datetimeoffset](& $script:RouterDiagnosisClock)
            foreach ($part in [regex]::Matches($relative.Groups[1].Value, '(?i)(\d+)\s+(day|hour|minute)')) {
                $n = [double]$part.Groups[1].Value
                switch ($part.Groups[2].Value.ToLowerInvariant()) { 'day' { $at = $at.AddDays($n) } 'hour' { $at = $at.AddHours($n) } 'minute' { $at = $at.AddMinutes($n) } }
            }
            $reset = $at.ToString('o')
        }
    }
    return [pscustomobject]@{ refused=[bool]$refused; reset_at_utc=$reset }
}

function Test-RouterInputTooLarge {
    param([Parameter(Mandatory)][ValidateSet('codex','claude')][string]$Vendor, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $none = [pscustomobject]@{ too_large=$false; max_chars=$null; actual_chars=$null }
    if ($Vendor -ne 'codex') { return $none }
    # Codex echoes the prompt to stderr before its error, so only the last line counts: a prompt that
    # quotes this error must not classify itself. The request is deterministic, so retrying cannot help.
    $last = @($Text -split '\r?\n' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Last 1)
    if (-not $last.Count -or $last[0] -notmatch '"input_error_code"\s*:\s*"input_too_large"') { return $none }
    $max = [regex]::Match($last[0], '"max_chars"\s*:\s*(\d+)')
    $actual = [regex]::Match($last[0], '"actual_chars"\s*:\s*(\d+)')
    return [pscustomobject]@{
        too_large=$true
        max_chars=$(if ($max.Success) { [long]$max.Groups[1].Value } else { $null })
        actual_chars=$(if ($actual.Success) { [long]$actual.Groups[1].Value } else { $null })
    }
}

function Format-RouterResumeAfterEt {
    param([Parameter(Mandatory)][datetimeoffset]$AtUtc, [Parameter(Mandatory)][string]$Source)
    $et = [TimeZoneInfo]::ConvertTime($AtUtc, [TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time'))
    $prefix = if ($Source -eq 'recheck') { 'recheck after' } else { 'resume after' }
    return "$prefix $($et.ToString('ddd yyyy-MM-dd h:mm tt', [Globalization.CultureInfo]::InvariantCulture)) ET"
}

function Get-RouterResumeAfter {
    param([Parameter(Mandatory)][string[]]$Vendors)
    $now = [datetimeoffset]::UtcNow
    $blocks = @(Read-RouterJsonArray -Path (Join-Path (Get-RouterStateDir) 'vendor-blocks.json'))
    $times = foreach ($vendor in @($Vendors | Select-Object -Unique)) {
        $at = $null; $source = $null
        $usage = if ($vendor -eq 'codex') { Get-RouterCodexUsage } else { Get-RouterClaudeUsage }
        if ($null -ne $usage -and $usage.used_percent -ge (Get-RouterGuardPercent -Vendor $vendor) -and [datetimeoffset]$usage.resets_at_utc -gt $now) {
            $at = [datetimeoffset]$usage.resets_at_utc; $source = 'usage-reset'
        }
        foreach ($block in $blocks) {
            if (-not $block.PSObject.Properties['vendor'] -or -not $block.PSObject.Properties['reset_at_utc'] -or $block.vendor -ne $vendor) { continue }
            $reset = [datetimeoffset]$block.reset_at_utc
            if ($reset -le $now -or ($null -ne $at -and $reset -lt $at)) { continue }
            $at = $reset
            $source = if ($block.PSObject.Properties['resume_after_source']) { $block.resume_after_source }
                elseif ($block.PSObject.Properties['blocked_at_utc'] -and ($reset - [datetimeoffset]$block.blocked_at_utc).TotalSeconds -eq 3600) { 'recheck' }
                else { 'refusal-reset' }
        }
        if ($null -ne $at) { [pscustomobject]@{ at=$at; source=$source } }
    }
    $first = @($times | Sort-Object at | Select-Object -First 1)
    return [pscustomobject]@{
        resume_after_utc=$(if ($first.Count) { $first[0].at.ToUniversalTime().ToString('o') } else { $null })
        resume_after_source=$(if ($first.Count) { $first[0].source } else { $null })
        resume_after_et=$(if ($first.Count) { Format-RouterResumeAfterEt -AtUtc $first[0].at -Source $first[0].source } else { $null })
    }
}

# Statuspage component statuses that take a lane out of service.
$script:RouterOutageStatuses = @('partial_outage', 'major_outage', 'under_maintenance')

function Get-RouterVendorBlocked {
    param([Parameter(Mandatory)][ValidateSet('codex','claude')][string]$Vendor, [hashtable]$UsageReadings, [string]$Category)
    $now = [datetimeoffset](& $script:RouterDiagnosisClock)
    $path = Join-Path (Get-RouterStateDir) 'vendor-blocks.json'
    foreach ($entry in @(Read-RouterJsonArray -Path $path)) {
        if ($entry.vendor -eq $Vendor -and $entry.PSObject.Properties['reason'] -and $entry.reason -eq 'vendor_incident') { return $true }
        if ($entry.PSObject.Properties['vendor'] -and $entry.PSObject.Properties['reset_at_utc'] -and
            $entry.vendor -eq $Vendor -and [datetimeoffset]$entry.reset_at_utc -gt $now) { return $true }
    }
    if ($Vendor -eq 'codex') { $usage = Get-RouterCodexUsage; return ($null -ne $usage -and $usage.used_percent -ge (Get-RouterGuardPercent -Vendor codex -Category $Category)) }
    $usage = Get-RouterClaudeUsage
    if ($null -ne $UsageReadings) { $UsageReadings['claude'] = $usage }
    return ($null -ne $usage -and $usage.used_percent -ge (Get-RouterGuardPercent -Vendor claude))
}

function Test-RouterConnectivity {
    param([Parameter(Mandatory)][ValidateSet('codex','claude')][string]$Vendor)
    $configPath = Join-Path (Get-RouterStateDir) 'vendor-status.json'
    if (-not (Test-Path -LiteralPath $configPath)) { $configPath = Join-Path $PSScriptRoot '../../references/model-router/vendor-status.json' }
    $lane = (Read-RouterJsonObject -Path $configPath).$Vendor
    $http = $false; $dns = $false
    try { $http = $null -ne (& $script:RouterDiagnosisHttp 'http://www.msftconnecttest.com/connecttest.txt') } catch { }
    try { $dns = [bool](& $script:RouterDiagnosisDns ([string]$lane.api_host)) } catch { }
    return [pscustomobject]@{ http=$http; dns=$dns; offline=(-not $http -and -not $dns) }
}

function Resolve-RouterDispatchFailure {
    param([Parameter(Mandatory)][ValidateSet('codex','claude')][string]$Vendor,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ErrorText)
    $checks = [ordered]@{ quota=$false; http=$null; dns=$null; status=$null; cache_hit=$false }
    $result = [pscustomobject]@{ verdict='unexplained'; detail=''; incident_id=$null; checks=$checks }
    $checks.quota = (Test-RouterLimitRefusal -Vendor $Vendor -Text $ErrorText).refused
    if ($checks.quota) { $result.verdict = 'quota'; $result.detail = 'Vendor limit refusal matched'; return $result }
    try {
        $configPath = Join-Path (Get-RouterStateDir) 'vendor-status.json'
        if (-not (Test-Path -LiteralPath $configPath)) { $configPath = Join-Path $PSScriptRoot '../../references/model-router/vendor-status.json' }
        $config = Read-RouterJsonObject -Path $configPath
        $lane = $config.$Vendor
        if (-not $lane.api_host -or -not $lane.components_url -or -not $lane.incidents_url -or -not @($lane.components).Count) { throw 'Incomplete vendor configuration' }
    } catch { $result.detail = "Component lookup configuration failed: $($_.Exception.Message)"; $checks.status = 'lookup_failed'; return $result }
    $connectivity = Test-RouterConnectivity -Vendor $Vendor
    $checks.http = $connectivity.http; $checks.dns = $connectivity.dns
    if (-not $checks.http -and -not $checks.dns) { $result.verdict = 'offline'; $result.detail = 'Connectivity HTTP probe and vendor API DNS lookup both failed'; return $result }
    try {
        $now = [datetimeoffset](& $script:RouterDiagnosisClock)
        $cachePath = Join-Path (Get-RouterStateDir) 'vendor-status-cache.json'
        $cache = @{}
        try {
            if (Test-Path -LiteralPath $cachePath) { $cache = Get-Content -LiteralPath $cachePath -Raw | ConvertFrom-Json -AsHashtable -DateKind String }
        } catch { $cache = @{} }
        $reading = $null
        if ($cache.ContainsKey($Vendor)) {
            try {
                $age = ($now - [datetimeoffset]$cache[$Vendor].fetched_at).TotalSeconds
                if ($age -ge 0 -and $age -lt 300 -and $cache[$Vendor].components_url -ceq $lane.components_url -and $cache[$Vendor].incidents_url -ceq $lane.incidents_url) {
                    $reading = $cache[$Vendor]; $checks.cache_hit = $true
                }
            } catch { $reading = $null }
        }
        if ($null -eq $reading) {
            $response = & $script:RouterDiagnosisHttp ([string]$lane.components_url)
            $map = @{}
            foreach ($component in $response.components) {
                # Vendors may reuse names outside this lane (for example Login).
                # Only monitored components participate in diagnosis or ambiguity checks.
                if ([string]$component.name -notin $lane.components) { continue }
                if (-not $component.name -or -not $component.id -or -not $component.status) { throw 'Malformed component response' }
                if ($map.ContainsKey([string]$component.name)) { throw "Duplicate component name: $($component.name)" }
                $map[[string]$component.name] = @{ id=[string]$component.id; status=[string]$component.status }
            }
            $reading = @{ fetched_at=$now.ToUniversalTime().ToString('o'); components=$map; components_url=$lane.components_url; incidents_url=$lane.incidents_url }
            $cache[$Vendor] = $reading
            Write-RouterJsonAtomic -Path $cachePath -Value $cache
        }
        # Recovery is component-specific, so quota and other incident siblings survive.
        $blockPath = Join-Path (Get-RouterStateDir) 'vendor-blocks.json'
        $blocks = @(Read-RouterJsonArray -Path $blockPath)
        $remaining = @($blocks | Where-Object {
            -not ($_.vendor -eq $Vendor -and $_.reason -eq 'vendor_incident' -and
                $reading.components.ContainsKey([string]$_.component) -and $reading.components[$_.component].status -cnotin $script:RouterOutageStatuses)
        })
        if ($remaining.Count -ne $blocks.Count) { Write-RouterJsonAtomic -Path $blockPath -Value $remaining }
        $missing = @($lane.components | Where-Object { -not $reading.components.ContainsKey([string]$_) })
        if ($missing.Count) { throw "Named component not found: $($missing -join ', ')" }
        # Only an outage blocks the lane. Statuspage's degraded_performance can stand for days while
        # calls succeed (OpenAI Responses: degraded since 2026-09-29), so it is recorded, not blocking.
        $degraded = @($lane.components | Where-Object { $reading.components[$_].status -cin $script:RouterOutageStatuses })
        $slow = @($lane.components | Where-Object { $reading.components[$_].status -cne 'operational' -and $_ -cnotin $degraded })
        if (-not $degraded.Count) {
            if ($slow.Count) { $checks.status = 'degraded'; $result.detail = "Degraded lane component (not blocking): $($slow -join ', ')" }
            else { $checks.status = 'operational'; $result.detail = 'Named lane components are operational' }
            return $result
        }
        $checks.status = 'non_operational'
        # The incident id is a courtesy detail. OpenAI's Statuspage serves components.json but returns 404 for
        # incidents/unresolved.json (checked 2026-10-01), so a failed incident lookup must not turn a real
        # non-operational component into "unexplained" and page Danny during a vendor outage.
        $incidents = $null
        try { $incidents = & $script:RouterDiagnosisHttp ([string]$lane.incidents_url) } catch { $incidents = $null }
        if ($null -eq $incidents -or -not $incidents.PSObject.Properties['incidents']) { $incidents = [pscustomobject]@{ incidents=@() } }
        foreach ($name in $degraded) {
            $componentId = $reading.components[$name].id
            $matched = @($incidents.incidents | Where-Object { @($_.components | Where-Object { $_.id -ceq $componentId }).Count } | Select-Object -First 1)
            $incidentId = if ($matched.Count) { [string]$matched[0].id } else { $null }
            $null = Add-RouterVendorBlock -Vendor $Vendor -Reason vendor_incident -Component $name -IncidentId $incidentId
            if ($name -ceq $degraded[0]) { $result.incident_id = $incidentId }
        }
        $result.verdict = 'vendor_incident'; $result.detail = "Non-operational lane component: $($degraded -join ', ')"
    } catch { $checks.status = 'lookup_failed'; $result.detail = "Component lookup failed: $($_.Exception.Message)" }
    return $result
}

if ($MyInvocation.InvocationName -ne '.') {
    if (-not $RouterLimitsCliVendor) { throw 'VENDOR_REQUIRED: -Vendor must be codex or claude' }
    if ($RouterLimitsCliRecordBlock) {
        $recordArgs = @{ Vendor=$RouterLimitsCliVendor; Reason=$RouterLimitsCliReason }
        if ($PSBoundParameters.ContainsKey('RouterLimitsCliResetAtUtc')) { $recordArgs.ResetAtUtc = $RouterLimitsCliResetAtUtc }
        $null = Add-RouterVendorBlock @recordArgs
    }
    $usage = if ($RouterLimitsCliWeekly) { Get-RouterCachedWeeklyUsage -Vendor $RouterLimitsCliVendor }
        elseif ($RouterLimitsCliVendor -eq 'codex') { Get-RouterCodexUsage } else { Get-RouterClaudeUsage }
    $block = @(Read-RouterJsonArray -Path (Join-Path (Get-RouterStateDir) 'vendor-blocks.json') | Where-Object { $_.vendor -eq $RouterLimitsCliVendor -and ($_.reason -eq 'vendor_incident' -or [datetimeoffset]$_.reset_at_utc -gt [datetimeoffset]::UtcNow) } | Select-Object -First 1)
    $blocked = ($block.Count -gt 0 -or ($null -ne $usage -and $usage.used_percent -ge (Get-RouterGuardPercent -Vendor $RouterLimitsCliVendor)))
    $result = [pscustomobject]@{ vendor=$RouterLimitsCliVendor; blocked=$blocked; reason=$(if ($block.Count) { $block[0].reason } elseif ($blocked) { $pct = Get-RouterGuardPercent -Vendor $RouterLimitsCliVendor; if ($RouterLimitsCliVendor -eq 'claude') { "Claude weekly usage at or above $pct%" } else { "Codex usage at or above $pct%" } } else { $null }); used_percent=$(if ($null -ne $usage) { $usage.used_percent } else { $null }); left_percent=$(if ($null -ne $usage) { [Math]::Max(0.0, 100.0 - [double]$usage.used_percent) } else { $null }); usage=(Format-RouterUsageText -Usage $usage); resets_at_utc=$(if ($null -ne $usage) { $usage.resets_at_utc } else { $null }) }
    if ($RouterLimitsCliVendor -eq 'claude') { $result | Add-Member -NotePropertyName session_percent -NotePropertyValue $(if ($null -ne $usage) { $usage.session_percent } else { $null }) }
    $result | Add-Member -NotePropertyName observed_at_utc -NotePropertyValue $(if ($null -ne $usage -and $usage.PSObject.Properties['observed_at_utc']) { ([datetimeoffset]$usage.observed_at_utc).ToUniversalTime().ToString('o') } else { $null })
    if ($RouterLimitsCliJson) { $result | ConvertTo-Json -Compress -Depth 5 } else {
        $status = if ($blocked) { 'blocked' } else { 'available' }
        "$(Format-RouterUsageMessage -Vendor $RouterLimitsCliVendor -Usage $result); $status"
    }
}
