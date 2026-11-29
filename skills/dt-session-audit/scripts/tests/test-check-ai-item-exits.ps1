Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot '../check-ai-item-exits.ps1'
$scratchRoot = Join-Path $HOME '.cache/ai15-own-transcript'
$fixture = Join-Path $scratchRoot ('ai-item-exits-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)
$transcript = Join-Path $fixture 'session.jsonl'
$passed = 0
$failed = 0
$originalConfigDir = $env:CLAUDE_CONFIG_DIR
$originalSessionIds = @($env:CLAUDE_SESSION_ID, $env:CLAUDE_CODE_SESSION_ID)
$originalCodex = @($env:CODEX_THREAD_ID, $env:CODEX_HOME)
# The suite may run inside either agent; isolate all ambient identities and roots.
$env:CODEX_THREAD_ID = $null
$env:CODEX_HOME = Join-Path $fixture 'codex'
$env:CLAUDE_SESSION_ID = $null
$env:CLAUDE_CODE_SESSION_ID = $null

function Assert-Check([bool]$Condition, [string]$Name) {
    if ($Condition) { $script:passed++; "PASS: $Name" }
    else { $script:failed++; "FAIL: $Name" }
}
function Set-Transcript([object[]]$Records) {
    $lines = @($Records | ForEach-Object { $_ | ConvertTo-Json -Depth 12 -Compress })
    [IO.File]::WriteAllLines($transcript, $lines)
}
function Invoke-Check {
    & $scriptPath -TranscriptPath $transcript -BaseUrl $baseUrl -Json | ConvertFrom-Json
}
function Assert-DiscoveryFailure([string]$Name) {
    $output = @(& pwsh -NoProfile -File $scriptPath -BaseUrl $baseUrl -Json 2>&1)
    Assert-Check ($LASTEXITCODE -eq 2 -and ($output -join ' ') -match 'TRANSCRIPT_NOT_FOUND') $Name
}

$listener = [Net.HttpListener]::new()
$server = $null
try {
    # OS-allocated loopback port; each run has isolated files and listener state.
    $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $probe.Start()
    $port = $probe.LocalEndpoint.Port
    $probe.Stop()
    $baseUrl = "http://127.0.0.1:$port"
    $listener.Prefixes.Add("$baseUrl/")
    $listener.Start()
    $rows = @(
        @{ num=12; title='Starter item'; lane='ai'; updated_at='2026-11-15T23:00:00Z' },
        @{ num=13; title='Already noted'; lane='ai'; updated_at='2026-11-16T10:01:00Z' },
        @{ num=14; title='Echoed add'; lane='ai'; updated_at='2026-11-15T23:00:00Z' },
        @{ num=15; title='Other workstation command'; lane='ai'; updated_at='2026-11-15T23:00:00Z' },
        @{ num=16; title='Untouched'; lane='ai'; updated_at='2026-11-15T23:00:00Z' },
        @{ num=17; title='Human lane'; lane='yours'; updated_at='2026-11-15T23:00:00Z' },
        @{ num=18; title='At start'; lane='ai'; updated_at='2026-11-16T10:00:00Z' }
    ) | ConvertTo-Json -Compress
    $requests = Join-Path $fixture 'requests.txt'
    $server = [PowerShell]::Create()
    [void]$server.AddScript({
        param($Http, $Body, $Log)
        try {
            while ($Http.IsListening) {
                $context = $Http.GetContext()
                [IO.File]::AppendAllText($Log, $context.Request.RawUrl + "`n")
                $bytes = [Text.Encoding]::UTF8.GetBytes($Body)
                $context.Response.ContentType = 'application/json'
                $context.Response.ContentLength64 = $bytes.Length
                $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                $context.Response.Close()
            }
        } catch { if ($Http.IsListening) { throw } }
    }).AddArgument($listener).AddArgument($rows).AddArgument($requests)
    $serverRun = $server.BeginInvoke()

    Set-Transcript @(
        @{ timestamp='2026-11-16T10:00:00Z'; type='user'; message=@{role='user'; content='Work on #12 Starter item.'} },
        @{ message=@{role='assistant'; content=@(@{type='tool_use'; input=@{command='pwsh -File "D:\Command Center\cc.ps1" update 13 --context "note"'}})} },
        @{ message=@{role='user'; content=@(@{type='tool_result'; content="#14 Echoed add`n#17 Human lane`n#18 At start"})} },
        @{ payload=@{type='function_call'; arguments='{"cmd":"pwsh -File cc.ps1 attempt 15 --note reason"}'} },
        @{ message=@{role='assistant'; content='Ordinary prose about #16 is not a command or echo.'} }
    )
    $result = Invoke-Check
    Assert-Check (($result.findings.num -join ',') -eq '12,14,15') 'flags starter, write echo and command across workstations'
    Assert-Check (-not $result.could_not_check) 'reachable server checked'
    Assert-Check (($result.touched_items -join ',') -eq '12,13,14,15,17,18') 'deduplicated touched numbers without incidental prose'
    Assert-Check (@($result.findings | Where-Object num -eq 13).Count -eq 0) 'updated after start is not flagged'
    Assert-Check (@($result.findings | Where-Object num -eq 18).Count -eq 0) 'updated exactly at start is not before start'
    Assert-Check ($result.findings[0].allowed_exits.Count -eq 3) 'three allowed exits in JSON'
    Assert-Check ((Get-Content $requests -Raw).Trim() -eq '/items/ready') 'all-workstation unauthenticated ready URL'
    $plain = @(& $scriptPath -TranscriptPath $transcript -BaseUrl $baseUrl)
    Assert-Check ($plain.Count -eq 3 -and $plain[0] -match '^#12 Starter item.*done.*--run-on/--after-item.*--next-action') 'plain output identifies item and exit choices'
    $override = & $scriptPath -TranscriptPath $transcript -SessionStartUtc '2026-11-15T22:00:00Z' -BaseUrl $baseUrl -Json | ConvertFrom-Json
    Assert-Check ($override.findings.Count -eq 0) 'explicit session start overrides transcript timestamp'

    Set-Transcript @(
        @{ timestamp='2026-11-16T10:00:00Z'; payload=@{role='user'; content=@(@{type='input_text'; text='Pick up #12 Starter item.'})} },
        @{ payload=@{type='function_call'; arguments='{"cmd":"cc.ps1 keep 12"}'} }
    )
    Assert-Check ((Invoke-Check).findings.Count -eq 1) 'Codex starter content and repeated command deduplicate'
    Set-Transcript @(@{timestamp='2026-11-16T10:00:00Z'; role='user'; content='No tracked work this session.'})
    $requestCount = @(Get-Content $requests).Count
    $empty = Invoke-Check
    Assert-Check ($empty.findings.Count -eq 0 -and $empty.touched_items.Count -eq 0) 'no touched items is clean'
    Assert-Check (@(Get-Content $requests).Count -eq $requestCount) 'no touched items skips HTTP'

    # Discover from an isolated config root and a cwd containing punctuation.
    $env:CLAUDE_CONFIG_DIR = Join-Path $fixture 'config'
    $projectCwd = Join-Path $fixture 'project with.dots'
    [void][IO.Directory]::CreateDirectory($projectCwd)
    Push-Location $projectCwd
    try {
        $projectName = (Get-Location).Path -replace '[^a-zA-Z0-9]', '-'
        $projectDir = Join-Path "$env:CLAUDE_CONFIG_DIR/projects" $projectName
        [void][IO.Directory]::CreateDirectory((Join-Path $projectDir 'nested'))
        $old = Join-Path $projectDir 'old.jsonl'
        $current = Join-Path $projectDir 'current.jsonl'
        Set-Transcript @(@{timestamp='2026-11-16T10:00:00Z'; role='user'; content='No tracked work.'})
        Copy-Item $transcript $old
        Set-Transcript @(@{timestamp='2026-11-16T10:00:00Z'; role='user'; content="Command Center item #12 (permanent id 123), workstation Tech HQ.`nContinue."})
        Copy-Item $transcript $current
        (Get-Item $old).LastWriteTimeUtc = [datetime]'2026-11-16T09:00:00Z'
        (Get-Item $current).LastWriteTimeUtc = [datetime]'2026-11-16T09:05:00Z'
        Set-Transcript @(@{timestamp='2026-11-16T10:00:00Z'; role='user'; content='Work on #16.'})
        Copy-Item $transcript (Join-Path $projectDir 'nested/newest.jsonl')
        Assert-DiscoveryFailure 'without identity, refuses unrelated main and nested transcripts'
        $env:CLAUDE_SESSION_ID = 'current'
        $discovered = & $scriptPath -BaseUrl $baseUrl -Json | ConvertFrom-Json
        Assert-Check (($discovered.touched_items -join ',') -eq '12' -and $discovered.findings.Count -eq 1) 'exact Claude transcript preserves Run header and encoded cwd; excludes nested transcript'
        $env:CLAUDE_SESSION_ID = $null
        $explicit = Invoke-Check
        Assert-Check (($explicit.touched_items -join ',') -eq '16') 'explicit path overrides automatic discovery'

        # A session id picks its own transcript even when another session's file is newer.
        $mine = Join-Path $projectDir 'aaaa1111-2222-3333-4444-555566667777.jsonl'
        Copy-Item $old $mine
        (Get-Item $mine).LastWriteTimeUtc = [datetime]'2026-11-16T08:00:00Z'
        foreach ($var in @('CLAUDE_SESSION_ID', 'CLAUDE_CODE_SESSION_ID')) {
            Set-Item "env:$var" 'aaaa1111-2222-3333-4444-555566667777'
            $byId = & $scriptPath -BaseUrl $baseUrl -Json | ConvertFrom-Json
            Assert-Check ($byId.touched_items.Count -eq 0) "$var selects the session's own transcript over a newer one"
            Set-Item "env:$var" $null
        }
        $env:CLAUDE_SESSION_ID = 'aaaa1111-2222-3333-4444-555566667777'
        $env:CLAUDE_CODE_SESSION_ID = 'current'
        Assert-Check ((& $scriptPath -BaseUrl $baseUrl -Json | ConvertFrom-Json).touched_items.Count -eq 0) 'primary Claude identity precedes fallback identity'

        $env:CODEX_THREAD_ID = '019abcde-1234-5678-9abc-123456789abc'
        $dated = Join-Path $env:CODEX_HOME 'sessions/2026/11/16'
        [void][IO.Directory]::CreateDirectory($dated)
        $rollout = Join-Path $dated "rollout-2026-11-16T10-00-00-$env:CODEX_THREAD_ID.jsonl"
        Copy-Item $old $rollout
        (Get-Item $rollout).LastWriteTimeUtc = [datetime]'2026-11-16T07:00:00Z'
        $decoy = Join-Path $dated 'rollout-2026-11-16T11-00-00-019abcde-1234-5678-9abc-ffffffffffff.jsonl'
        Copy-Item $current $decoy
        (Get-Item $decoy).LastWriteTimeUtc = [datetime]'2026-11-16T11:00:00Z'
        $own = & $scriptPath -BaseUrl $baseUrl -Json | ConvertFrom-Json
        Assert-Check ($own.touched_items.Count -eq 0) 'Codex own dated rollout wins over newer rollouts and both Claude ids'
        Assert-Check ((Invoke-Check).touched_items -join ',' -eq '16') 'explicit path overrides Codex and Claude identities'
        $duplicateDir = Join-Path $env:CODEX_HOME 'sessions/2026/11/17'
        [void][IO.Directory]::CreateDirectory($duplicateDir)
        $duplicate = Join-Path $duplicateDir ([IO.Path]::GetFileName($rollout))
        Copy-Item $rollout $duplicate
        Assert-DiscoveryFailure 'duplicate Codex rollouts fail closed across dated folders'
        Remove-Item -LiteralPath $duplicate
        $env:CODEX_THREAD_ID = '019abcde-1234-5678-9abc-000000000000'
        Assert-DiscoveryFailure 'missing Codex thread never falls back to Claude decoys'
        foreach ($invalid in @('*', '../current', '019abcde-1234-5678-9abc-123456789ab?')) {
            $env:CODEX_THREAD_ID = $invalid
            Assert-DiscoveryFailure "invalid Codex id is rejected before globbing: $invalid"
        }
        Assert-Check ((Invoke-Check).touched_items -join ',' -eq '16') 'explicit path remains authoritative with invalid Codex identity'
        $env:CODEX_THREAD_ID = $null
        $env:CLAUDE_SESSION_ID = $null
        $env:CLAUDE_CODE_SESSION_ID = $null
        # Run from another directory (e.g. the skill folder): the id still finds the transcript.
        Push-Location $fixture
        try {
            $env:CLAUDE_CODE_SESSION_ID = 'aaaa1111-2222-3333-4444-555566667777'
            $elsewhere = & $scriptPath -BaseUrl $baseUrl -Json | ConvertFrom-Json
            Assert-Check ($elsewhere.touched_items.Count -eq 0) 'session id finds the transcript from another working directory'
            $otherProject = Join-Path "$env:CLAUDE_CONFIG_DIR/projects" 'another-project'
            [void][IO.Directory]::CreateDirectory($otherProject)
            $duplicateClaude = Join-Path $otherProject ([IO.Path]::GetFileName($mine))
            Copy-Item $mine $duplicateClaude
            Assert-DiscoveryFailure 'ambiguous Claude cross-project matches fail closed'
            Push-Location $projectCwd
            try { Assert-DiscoveryFailure 'ambiguous Claude matches fail closed even in original cwd' }
            finally { Pop-Location }
            Remove-Item -LiteralPath $duplicateClaude
            $env:CLAUDE_CODE_SESSION_ID = 'ffff0000-0000-0000-0000-000000000000'
            $unknown = @(& pwsh -NoProfile -File $scriptPath -BaseUrl $baseUrl -Json 2>&1)
            Assert-Check ($LASTEXITCODE -ne 0 -and ($unknown -join ' ') -match 'TRANSCRIPT_NOT_FOUND.*ffff0000') 'unknown session id fails with TRANSCRIPT_NOT_FOUND, never another file'
        } finally { Pop-Location; $env:CLAUDE_CODE_SESSION_ID = $null }

        Remove-Item -LiteralPath $old, $current, $mine
        $missing = @(& pwsh -NoProfile -File $scriptPath -BaseUrl $baseUrl 2>&1)
        Assert-Check ($LASTEXITCODE -ne 0 -and ($missing -join ' ') -match 'TRANSCRIPT_NOT_FOUND') 'nested-only folder fails with TRANSCRIPT_NOT_FOUND'
        $env:CLAUDE_CONFIG_DIR = Join-Path $fixture 'missing-config'
        $missing = @(& pwsh -NoProfile -File $scriptPath -BaseUrl $baseUrl 2>&1)
        Assert-Check ($LASTEXITCODE -ne 0 -and ($missing -join ' ') -match 'TRANSCRIPT_NOT_FOUND') 'missing project folder fails with TRANSCRIPT_NOT_FOUND'
        $missing = @(& pwsh -NoProfile -File $scriptPath -TranscriptPath (Join-Path $fixture 'nope.jsonl') -BaseUrl $baseUrl 2>&1)
        Assert-Check ($LASTEXITCODE -ne 0 -and ($missing -join ' ') -match 'TRANSCRIPT_NOT_FOUND') 'missing explicit transcript fails with TRANSCRIPT_NOT_FOUND'
    } finally { Pop-Location }

    $listener.Stop()
    $server.EndInvoke($serverRun)
    Set-Transcript @(@{timestamp='2026-11-16T10:00:00Z'; role='user'; content='Finish #12 Starter item.'})
    $unreachable = Invoke-Check
    Assert-Check ($unreachable.could_not_check -and $unreachable.findings.Count -eq 0) 'unreachable returns explicit unknown, no findings'
    $output = @(& pwsh -NoProfile -File $scriptPath -TranscriptPath $transcript -BaseUrl $baseUrl)
    Assert-Check ($LASTEXITCODE -eq 0 -and $output.Count -eq 1 -and $output[0] -match 'could not check') 'unreachable prints one line and exits zero'
} finally {
    $env:CLAUDE_CONFIG_DIR = $originalConfigDir
    $env:CLAUDE_SESSION_ID = $originalSessionIds[0]
    $env:CLAUDE_CODE_SESSION_ID = $originalSessionIds[1]
    $env:CODEX_THREAD_ID = $originalCodex[0]
    $env:CODEX_HOME = $originalCodex[1]
    $listener.Close()
    if ($null -ne $server) { $server.Dispose() }
    $resolved = [IO.Path]::GetFullPath($fixture)
    $tempPrefix = [IO.Path]::GetFullPath($scratchRoot).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $resolved.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase)) { throw 'Fixture cleanup escaped scratch root.' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
# The backstop that runs this check must consult the full open-item and owner inventory.
$skillText = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '../../SKILL.md')).Replace("`r`n", "`n")
$backstop = [regex]::Match($skillText, '(?s)7\. \*\*Command Center backstop:\*\*.*?(?=\n8\. )').Value
$ownership = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '../../references/hygiene-ownership.md'))
Assert-Check ($backstop.Contains('references/hygiene-ownership.md') -and $backstop.Contains('cc.ps1" list` (no `--workstation` filter') -and $backstop.Contains('live session owners') -and $backstop.Contains('blocks creation')) 'backstop lists all open items and live owners before any write'
Assert-Check (-not ($backstop -match 'list --workstation') -and $backstop.Contains('rather than add a duplicate') -and $backstop.Contains('keep its owner') -and $backstop.Contains('to the master once')) 'backstop never narrows its inventory and keeps owner, no-duplicate and once-only rules'
Assert-Check ($ownership.Contains('SKILL step 7') -and $ownership.Contains('no `--workstation` filter')) 'ownership reference covers the backstop with an unfiltered inventory'
"SUMMARY: $passed passed; $failed failed"
if ($failed) { exit 1 }
