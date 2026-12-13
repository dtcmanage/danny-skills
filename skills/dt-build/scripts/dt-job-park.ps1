#Requires -Version 7.0
[CmdletBinding()]
param([string]$ParkRecord)

# Cross-build interface: keep each spelling in one place.
$script:DtJobParkCapability = 'defer-until-turn-end'
$script:DtJobParkDeferField = 'defer_until_turn_end'

function Get-DtJobParkHost {
    param([string]$Url)
    $uri = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -ne 'http' -or $uri.Host -notin @('127.0.0.1', '[::1]', '::1') -or
        $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -ne '/') {
        throw 'DT_JOB_PARK_HOST: CC_HOST_URL must be direct numeric HTTP loopback.'
    }
    return $uri.GetLeftPart([UriPartial]::Authority)
}

function Invoke-DtJobParkHttp {
    param([string]$Url, [string]$Method = 'GET', [string]$Owner, $Body, [int]$TimeoutMs = 2000)
    # New cookie-free handler per request; ignore proxy environment and never follow redirects.
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseCookies = $false; $handler.UseProxy = $false; $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromMilliseconds([Math]::Max(1, $TimeoutMs))
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method), $Url)
    if ($Owner) { [void]$request.Headers.TryAddWithoutValidation('X-CC-Session-Id', $Owner) }
    if ($null -ne $Body) { $request.Content = [Net.Http.StringContent]::new(($Body | ConvertTo-Json -Depth 12 -Compress), [Text.Encoding]::UTF8, 'application/json') }
    $response = $null
    $cancel = [Threading.CancellationTokenSource]::new($TimeoutMs)
    try {
        # HeadersRead preserves a definite HTTP rejection even if its body then hangs.
        $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cancel.Token).GetAwaiter().GetResult()
        $status = [int]$response.StatusCode
        if ($status -lt 200 -or $status -ge 300) { return @{ status = $status; body = $null } }
        $raw = $response.Content.ReadAsStringAsync($cancel.Token).GetAwaiter().GetResult()
        return @{ status = $status; body = ($raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop) }
    }
    finally { $cancel.Dispose(); if ($response) { $response.Dispose() }; $request.Dispose(); $client.Dispose() }
}

function Test-DtJobParkOwnerSafe {
    param($Owner, [string]$SessionId)
    foreach ($key in @('id','is_open','engine','conversation_id','active_session_id','provider_session_id','launch_gen','exec_unit','role','segment_status','read_only')) {
        if (-not $Owner.Contains($key) -or $null -eq $Owner[$key]) { return $false }
    }
    return ($Owner.id -ceq $SessionId -and $Owner.is_open -is [bool] -and $Owner.is_open -eq $true -and
        $Owner.engine -cin @('codex','claude') -and $Owner.segment_status -ceq 'active' -and
        $Owner.active_session_id -ceq $SessionId -and $Owner.read_only -is [bool] -and $Owner.read_only -eq $false -and
        $Owner.role -cin @('regular','child','master') -and
        -not [string]::IsNullOrWhiteSpace($Owner.conversation_id) -and
        -not [string]::IsNullOrWhiteSpace($Owner.provider_session_id) -and
        ($Owner.launch_gen -is [long] -or $Owner.launch_gen -is [int]) -and $Owner.launch_gen -ge 0 -and
        $Owner.exec_unit -match '^ccv2-session-[A-Za-z0-9_-]+-g[0-9]+\.scope$')
}

function Get-DtJobParkEligibility {
    param([string]$RunFolder)
    # Cheap negative checks never contact the host. Uncertainty is a refusal for park,
    # and is silently ignored by the foreground wait guard.
    $code = 'DT_JOB_PARK_IDENTITY'
    try {
        if ($env:CC_WORKER -or $env:DT_JOB_ID) { return @{ code = 'DT_JOB_PARK_WORKER' } }
        if ($CoordinatorId -or $env:DT_BUILD_COORDINATOR_ID -or $env:DT_BUILD_HEADLESS) { return @{ code = 'DT_JOB_PARK_COORDINATOR' } }
        if (-not $env:CC_SESSION_ID -or $env:CC_SESSION_ID -notmatch '^[A-Za-z0-9_-]{1,128}$') { return @{ code = $code } }
        $entry = Get-DtJobRegistryEntry -RunFolder $RunFolder
        # A managed run already has a durable lifecycle. Reject conservatively even
        # when the registry cannot associate its coordinator with the caller.
        if ($entry -and $entry.PSObject.Properties['managed'] -and $entry.managed) { return @{ code = 'DT_JOB_PARK_MANAGED' } }
        $lease = Get-DtJobLease -RunFolder $RunFolder
        if ($lease -and $lease.PSObject.Properties['session_id'] -and $lease.session_id -ceq $env:CC_SESSION_ID) { return @{ code = 'DT_JOB_PARK_COORDINATOR' } }
        $code = 'DT_JOB_PARK_HOST'
        $url = Get-DtJobParkHost $env:CC_HOST_URL
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $code = 'DT_JOB_PARK_SESSION'
        $reply = Invoke-DtJobParkHttp -Url "$url/sessions/$($env:CC_SESSION_ID)" -TimeoutMs 1000
        $owner = $reply.body
        if ($reply.status -ne 200 -or -not (Test-DtJobParkOwnerSafe $owner $env:CC_SESSION_ID)) { return @{ code = $code } }
        $code = 'DT_JOB_PARK_CGROUP'
        $source = if ($env:DT_JOB_PARK_CGROUP_PATH) { $env:DT_JOB_PARK_CGROUP_PATH } else { '/proc/self/cgroup' }
        $groups = [IO.File]::ReadAllText($source)
        if ($groups -notmatch ('(?m)(?:^|/)' + [regex]::Escape($owner.exec_unit) + '(?:/|\r?$)')) { return @{ code = $code } }
        $code = 'DT_JOB_PARK_CAPABILITY'
        $remaining = 1900 - [int]$clock.ElapsedMilliseconds
        if ($remaining -le 0) { return @{ code = $code } }
        $version = Invoke-DtJobParkHttp -Url "$url/version" -TimeoutMs $remaining
        if ($version.status -ne 200 -or -not $version.body.Contains('capabilities') -or
            $version.body.capabilities -isnot [array] -or $script:DtJobParkCapability -cnotin $version.body.capabilities) { return @{ code = $code } }
        $identity = [ordered]@{}
        foreach ($key in @('id','is_open','engine','conversation_id','active_session_id','provider_session_id','launch_gen','exec_unit','role','segment_status','read_only')) { $identity[$key] = $owner[$key] }
        return @{ code = 'eligible'; owner = $identity; host_url = $url }
    }
    catch { return @{ code = $code } }
}

function Write-DtJobParkRecord {
    param([string]$Path, $Value)
    Write-DtJobAtomic -Path $Path -Content ($Value | ConvertTo-Json -Depth 16)
}

function Get-DtJobParkNotification {
    param([string]$RunFolder, [string]$JobId)
    $dir = Join-Path $RunFolder 'parks'
    if (-not (Test-Path -LiteralPath $dir)) { return $null }
    foreach ($file in Get-ChildItem -LiteralPath $dir -Filter 'p-*.json' -File) {
        try {
            $p = Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json -AsHashtable
            if ($p.notifier_job_id -ceq $JobId) {
                return @{ park_id = $p.park_id; outcome = $p.outcome; detail = $p.detail; request_id = $p.request_id }
            }
        }
        catch { } # A damaged park never breaks status for the original jobs.
    }
    return $null
}

function Start-DtJobParkNotifier {
    param([string]$Path)
    # Reuse start and its reentrant run lock, registered command runner and setsid.
    & {
        $Kind = 'command'; $Command = $null; $FromJob = $null
        $ScriptPath = Join-Path $PSScriptRoot 'dt-job-park.ps1'
        $ArgumentList = @('-ParkRecord', $Path); $DependsOn = @(); $Mutates = @()
        $ExclusiveReason = $null; $TimeoutSec = 0; $Writes = $false; $ReadOnly = $true
        $Category = $null; $Vendor = $null; $Model = $null; $Json = $true
        $PassEnv = @('DT_JOB_PARK_WAIT_SEC','DT_JOB_PARK_POST_TIMEOUT_MS','DT_JOB_STALL_SEC','DT_JOB_HEARTBEAT_SEC')
        Invoke-DtJobStart | ConvertFrom-Json
    }
}

function Invoke-DtJobPark {
    $eligible = Get-DtJobParkEligibility -RunFolder $RunFolder
    if ($eligible.code -ne 'eligible') { throw "$($eligible.code): park requires an unmanaged native interactive owner and host defer capability." }
    $root = (Get-DtJobPaths -RunFolder $RunFolder).Root
    $parks = Join-Path $root 'parks'
    if ($Retry) {
        if ($Retry -notmatch '^p-[a-f0-9]{64}$') { throw 'DT_JOB_PARK_RETRY: invalid park id.' }
        $path = Join-Path $parks "$Retry.json"
        $park = Invoke-DtJobLocked -RunFolder $RunFolder -Action {
            if (-not (Test-Path -LiteralPath $path)) { throw 'DT_JOB_PARK_RETRY: park not found.' }
            $p = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json -AsHashtable
            if ($p.outcome -ne 'failed') { throw "DT_JOB_PARK_RETRY: $($p.outcome) cannot be retried." }
            if (($p.owner | ConvertTo-Json -Compress) -cne ($eligible.owner | ConvertTo-Json -Compress)) {
                # Compare identity fields below; extra host presentation fields may change.
                foreach ($key in @('id','engine','conversation_id','active_session_id','provider_session_id','launch_gen','exec_unit')) {
                    if ($p.owner[$key] -cne $eligible.owner[$key]) { throw 'DT_JOB_PARK_OWNER: owner changed; re-park manually.' }
                }
            }
            $p.outcome = 'registered'; $p.detail = 'explicit retry'
            Write-DtJobParkRecord $path $p
            $job = Start-DtJobParkNotifier $path
            $p.notifier_job_id = $job.job_id
            Write-DtJobParkRecord $path $p
            $p
        }
    }
    else {
        $ids = @($script:DtJobIds | Sort-Object -Unique)
        if (-not $ids.Count -or $ids.Count -gt 32 -or @($ids | Where-Object { $_ -notmatch '^j-[0-9]+$' }).Count) { throw 'DT_JOB_PARK_JOBS: supply 1..32 original job ids.' }
        if ($ids.Count -eq 1 -and -not $Any -and -not $All) { $All = $true }
        if ($Any -eq $All) { throw 'DT_JOB_PARK_MODE: specify exactly one of -Any or -All.' }
        if (-not $ParkCheckpoint -or -not (Test-Path -LiteralPath $ParkCheckpoint -PathType Leaf) -or
            [string]::IsNullOrWhiteSpace([IO.File]::ReadAllText((Resolve-Path -LiteralPath $ParkCheckpoint).ProviderPath))) { throw 'DT_JOB_PARK_CHECKPOINT: save a nonempty checkpoint first.' }
        if ([string]::IsNullOrWhiteSpace($ResumeInstruction) -or $ResumeInstruction.Trim().Length -lt 12 -or
            [Text.Encoding]::UTF8.GetByteCount($ResumeInstruction) -gt 1200) { throw 'DT_JOB_PARK_RESUME: supply a useful continuation instruction (12 characters to 1200 UTF-8 bytes).' }
        $checkpointPath = (Resolve-Path -LiteralPath $ParkCheckpoint).ProviderPath
        if ([Text.Encoding]::UTF8.GetByteCount($checkpointPath) -gt 700) { throw 'DT_JOB_PARK_CHECKPOINT: checkpoint path exceeds 700 UTF-8 bytes.' }
        $hash = (Get-FileHash -LiteralPath $checkpointPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $mode = if ($Any) { 'Any' } else { 'All' }
        $identity = @($eligible.owner.id, $eligible.owner.engine, $eligible.owner.conversation_id, $eligible.owner.active_session_id,
            $eligible.owner.provider_session_id, $eligible.owner.launch_gen, $eligible.owner.exec_unit, ($ids -join ','), $mode, $checkpointPath, $hash, $ResumeInstruction) | ConvertTo-Json -Compress
        $parkId = 'p-' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($identity))).ToLowerInvariant()
        $path = Join-Path $parks "$parkId.json"
        $park = Invoke-DtJobLocked -RunFolder $RunFolder -Action {
            $records = @(foreach ($id in $ids) {
                try {
                    $r = Get-DtJobRecord -RunFolder $RunFolder -JobId $id
                    if (-not $r -or $r.status -notin $script:DtJobStatuses) { throw 'invalid ledger' }
                    $r
                }
                catch { throw "DT_JOB_PARK_JOBS: missing or invalid ledger for $id" }
            })
            if (@($records | Where-Object { -not (Test-DtJobTerminal $_.status) }).Count -eq 0) { return @{ direct = $true } }
            if (Test-Path -LiteralPath $path) {
                $existing = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json -AsHashtable
                if (-not $existing.notifier_job_id) { throw 'DT_JOB_PARK_NOTIFIER: incomplete registration; inspect the saved record and recover manually.' }
                return $existing
            }
            New-Item -ItemType Directory -Path $parks -Force | Out-Null
            $p = [ordered]@{ park_id = $parkId; run_folder = $root; run_id = $(if ($RunId) { $RunId } else { Split-Path -Leaf $root }); owner = $eligible.owner;
                host_url = $eligible.host_url; job_ids = $ids; mode = $mode; checkpoint = $checkpointPath; checkpoint_sha256 = $hash;
                resume_instruction = $ResumeInstruction; request_id = [guid]::NewGuid().ToString('N'); created_utc = [DateTime]::UtcNow.ToString('o');
                outcome = 'registered'; detail = $null; ledger_result = $null; notifier_job_id = $null }
            Write-DtJobParkRecord $path $p
            $job = Start-DtJobParkNotifier $path
            $p.notifier_job_id = $job.job_id
            Write-DtJobParkRecord $path $p
            $p
        }
        if ($park.Contains('direct')) {
            $Foreground = $true; $TimeoutSec = 1
            return Invoke-DtJobWait
        }
    }
    $active = $park.outcome -in @('registered','waiting')
    $instruction = if ($active) { 'Save these identities and the checkpoint. End the native turn with work pending; do not close the session.' }
        elseif ($park.outcome -eq 'failed') { "Notification failed. Inspect status, then explicitly retry with dt-job park -RunFolder <run> -Retry $($park.park_id)." }
        else { "Existing notification outcome: $($park.outcome). Inspect its saved record; no notifier was started and no automatic retry is permitted." }
    $receipt = [ordered]@{ result = $(if ($active) { 'parked' } else { "park_$($park.outcome)" }); park_id = $park.park_id; notifier_job_id = $park.notifier_job_id; request_id = $park.request_id;
        outcome = $park.outcome; instruction = $instruction }
    if ($Json) { return ($receipt | ConvertTo-Json -Compress) }
    return ($receipt | ConvertTo-Json)
}

function Invoke-DtJobParkNotifier {
    param([string]$Path)
    $initial = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable
    $run = $initial.run_folder
    # The starter holds the run lock until notifier_job_id is durable. Claim once.
    $p = Invoke-DtJobLocked -RunFolder $run -Action {
        $p = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable
        if ($p.outcome -ne 'registered') { throw 'DT_JOB_PARK_NOTIFIER: already claimed; no automatic retry.' }
        $p.outcome = 'waiting'; Write-DtJobParkRecord $Path $p; $p
    }
    try {
        if (-not $p.ledger_result) {
            $waitSec = 240
            if ($env:DT_JOB_PARK_WAIT_SEC) { $waitSec = [Math]::Max(1, [Math]::Min(240, [int]$env:DT_JOB_PARK_WAIT_SEC)) }
            # The runner counts changes in this job's logs folder even for readers.
            # Leave heartbeat headroom for wait/reconcile overhead; repeated stdout is not novel output.
            $heartbeatSec = Get-DtJobSettingSec -Name 'DT_JOB_HEARTBEAT_SEC' -Default $script:DtJobHeartbeatSec
            $waitSec = [Math]::Max(1, [Math]::Min($waitSec, [Math]::Floor($heartbeatSec / 2)))
            $waitSec = [Math]::Max(1, [Math]::Min($waitSec, [Math]::Floor((Get-DtJobSettingSec -Name 'DT_JOB_STALL_SEC' -Default 1200) / 4)))
            $logDir = Join-Path (Join-Path (Get-DtJobPaths -RunFolder $run).Jobs $p.notifier_job_id) 'logs'
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
            $progressPath = Join-Path $logDir 'park-progress.log'
            while ($true) {
                Add-Content -LiteralPath $progressPath -Value "$([DateTime]::UtcNow.ToString('o')) park $($p.park_id): foreground wait renewal ($waitSec seconds)"
                $null = & (Join-Path $PSScriptRoot 'dt-job.ps1') reconcile -RunFolder $run -AllowTempRunFolder -Json
                foreach ($id in $p.job_ids) {
                    $r = Get-DtJobRecord -RunFolder $run -JobId $id
                    if (-not $r -or $r.status -notin $script:DtJobStatuses) { throw "missing or invalid ledger for $id" }
                    if ($id -ceq $p.notifier_job_id) { throw 'notifier cannot watch itself' }
                }
                $args = @{ Verb = 'wait'; RunFolder = $run; JobId = ($p.job_ids -join ','); TimeoutSec = $waitSec; Foreground = $true; Json = $true; AllowTempRunFolder = $true }
                $args[$p.mode] = $true
                $result = & (Join-Path $PSScriptRoot 'dt-job.ps1') @args | ConvertFrom-Json -AsHashtable
                if ($result.result -ne 'wait_timeout') { break }
            }
            $p.ledger_result = $result
        }
    }
    catch { $p.ledger_result = @{ result = 'failure'; detail = $_.Exception.Message.Substring(0, [Math]::Min(400, $_.Exception.Message.Length)) } }
    # Reconciliation's orphaned/failed statuses remain actual results, never success.
    Write-DtJobParkRecord $Path $p
    try {
        $url = Get-DtJobParkHost $p.host_url
        $check = Invoke-DtJobParkHttp -Url "$url/sessions/$($p.owner.id)"
        if ($check.status -ne 200) { throw 'owner unavailable' }
        $current = $check.body
        if ($current.Contains('is_open') -and $current.is_open -eq $false) { $p.outcome = 'stopped'; $p.detail = 'stopped: session closed' }
        else {
            if (-not (Test-DtJobParkOwnerSafe $current $p.owner.id)) { throw 'owner unsafe' }
            foreach ($key in @('id','engine','conversation_id','active_session_id','provider_session_id','launch_gen','exec_unit')) {
                if ($current[$key] -cne $p.owner[$key]) { throw 'owner changed' }
            }
            $version = Invoke-DtJobParkHttp -Url "$url/version"
            if ($version.status -ne 200 -or $version.body.capabilities -isnot [array] -or $script:DtJobParkCapability -cnotin $version.body.capabilities) { throw 'owner host capability unavailable' }
        }
    }
    catch { $p.outcome = 'stopped'; $p.detail = 'stopped: owner changed' }
    if ($p.outcome -eq 'stopped') { Write-DtJobParkRecord $Path $p; Write-Output $p.detail; return 3 }
    $escape = { param($s) [Security.SecurityElement]::Escape([string]$s) }
    $actual = $p.ledger_result
    $event = if ($actual.result -eq 'stalled') { 'stalled' } elseif ($actual.result -eq 'failure' -or
        ($actual.Contains('jobs') -and @($actual.jobs | Where-Object { $_.status -ne 'succeeded' }).Count)) { 'failure' } else { 'finished' }
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add("event=$event result=$($actual.result)")
    if ($actual.Contains('jobs')) { foreach ($job in $actual.jobs) { $lines.Add("$($job.job_id) $($job.status) exit=$($job.exit_code)") } }
    if ($actual.Contains('stalled')) { foreach ($job in $actual.stalled) { $lines.Add("$($job.job_id) stalled") } }
    if ($actual.Contains('detail')) { $lines.Add([string]$actual.detail) }
    $resultText = $lines -join "`n"
    $truncated = $false
    while ([Text.Encoding]::UTF8.GetByteCount((& $escape $resultText)) -gt 1000) {
        $resultText = $resultText.Substring(0, $resultText.Length - 1); $truncated = $true
    }
    if ($truncated) { $resultText += "`n[truncated; full actual result is in the saved park record]" }
    $text = "<task-notification>`nrun=$(& $escape $p.run_id) jobs=$($p.job_ids -join ',')`n$(& $escape $resultText)`ncheckpoint=$(& $escape $p.checkpoint)`nresume=$(& $escape $p.resume_instruction)`n</task-notification>"
    if ([Text.Encoding]::UTF8.GetByteCount($text) -gt 4096) {
        $p.outcome = 'failed'; $p.detail = 'notification exceeds 4096 UTF-8 bytes'
        Write-DtJobParkRecord $Path $p; Write-Output $p.detail; return 2
    }
    $body = @{ text = $text; request_id = $p.request_id }
    $body[$script:DtJobParkDeferField] = $true
    # Write uncertainty BEFORE send: a crash after admission must never authorize retry.
    $p.outcome = 'unknown'; $p.detail = 'POST outcome unknown; no automatic retry'
    Write-DtJobParkRecord $Path $p
    try {
        $postTimeout = 2000
        if ($env:DT_JOB_PARK_POST_TIMEOUT_MS) { $postTimeout = [Math]::Max(100, [Math]::Min(2000, [int]$env:DT_JOB_PARK_POST_TIMEOUT_MS)) }
        $reply = Invoke-DtJobParkHttp -Url "$url/sessions/$($p.owner.id)/messages" -Method POST -Owner $p.owner.id -Body $body -TimeoutMs $postTimeout
        if ($reply.status -ge 400 -and $reply.status -lt 600) { $p.outcome = 'failed'; $p.detail = "HTTP $($reply.status); explicit retry permitted with same request_id" }
        elseif ($reply.body -and $reply.body.Contains('admission') -and $reply.body.admission -eq 'not_admitted') { $p.outcome = 'failed'; $p.detail = 'not_admitted; explicit retry permitted with same request_id' }
        elseif ($reply.body -and $reply.body.Contains('status') -and $reply.body.status -like '*may not have been delivered*') { } # Explicit uncertainty overrides any receipt or delivered flag.
        elseif ($reply.body -and
            (($reply.body.Contains('queued') -and @($reply.body.queued | Where-Object { $_.id -ceq $p.request_id -and $_.Contains('uncertain') -and $_.uncertain }).Count -gt 0) -or
             ($reply.body.Contains('state') -and $reply.body.state -in @('sending','transport_accepted','uncertain')))) { } # Host per-receipt uncertainty also overrides success matches.
        elseif ($reply.status -ge 200 -and $reply.status -lt 300 -and $reply.body -and
            (($reply.body.Contains('delivered') -and $reply.body.delivered -is [bool] -and $reply.body.delivered) -or
             ($reply.body.Contains('request_id') -and $reply.body.request_id -is [string] -and $reply.body.request_id -ceq $p.request_id) -or
             ($reply.body.Contains('queued') -and @($reply.body.queued | Where-Object { $_.id -ceq $p.request_id }).Count -gt 0))) {
            $p.outcome = 'delivered'; $p.detail = 'host transport acknowledged; native execution unconfirmed'
        }
    }
    catch { } # Transport/parse failure after send is unknown, never known-failed.
    Write-DtJobParkRecord $Path $p
    Write-Output "park $($p.park_id): $($p.outcome): $($p.detail)"
    if ($p.outcome -eq 'delivered') { return 0 }
    if ($p.outcome -eq 'failed') { return 2 }
    return 4
}

if ($MyInvocation.InvocationName -ne '.') {
    if (-not $ParkRecord) { throw 'DT_JOB_PARK_NOTIFIER: -ParkRecord required.' }
    $notifierPath = $ParkRecord
    . (Join-Path $PSScriptRoot 'dt-job.ps1')
    $notifierExit = 4
    Invoke-DtJobParkNotifier -Path $notifierPath | ForEach-Object {
        if ($_ -is [int]) { $notifierExit = $_ } else { Write-Output $_ }
    }
    exit $notifierExit
}
