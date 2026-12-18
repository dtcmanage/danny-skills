Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../../../..')).Path
. (Join-Path $repo 'scripts/model-router/vendor-limits.ps1')
# Extract only the production decision function; never execute the live watcher tick.
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../dt-build-watcher.ps1'), [ref]$tokens, [ref]$errors)
$node = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-WatcherVendorState' }, $true)
. ([scriptblock]::Create($node.Extent.Text))
foreach ($name in 'Get-WatcherDecision','Get-WatcherLaunches') {
    $node = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    . ([scriptblock]::Create($node.Extent.Text))
}
# Isolate run lifecycle prerequisites; keep the production decision, persisted
# launches reader, and canonical vendor/grant policy under test.
function Get-DtJobPaths { param($RunFolder) [pscustomobject]@{ KillFailed=(Join-Path $RunFolder 'kill-failed'); Launches=(Join-Path $RunFolder 'launches.jsonl') } }
function Read-DtJobText { param($Path) [IO.File]::ReadAllText($Path) }
function Get-DtJobRunState { param($BuildStatePath) [pscustomobject]@{run_status='runnable';last_consumed_event_seq=0} }
function Get-WatcherTriggerSeq { param($RunFolder) 1 }
function Get-DtJobLease { param($RunFolder) $null }
function ConvertTo-DtJobUtc { param($Value) ([datetimeoffset]$Value).UtcDateTime }
function Get-DtJobEvents { param($RunFolder) @() }
function Get-WatcherCheckpointFingerprint { param($BuildStatePath) $null }
$script:WatcherMaxAttempts=4
$script:WatcherRunLaunchWindowMin=60
$script:WatcherAbsoluteLaunchCap=30
$script:WatcherConsecutiveThrashLaunches=2
$script:WatcherRunLaunchCap=6
$prior = @{}
foreach ($name in 'DT_MODEL_ROUTER_STATE','DT_ROUTER_GUARD_OVERRIDE','DT_BUILD_VENDOR_LIMITS_SCRIPT') {
    $prior[$name] = [Environment]::GetEnvironmentVariable($name)
    [Environment]::SetEnvironmentVariable($name, $null)
}
$scratch = Join-Path $HOME ('.cache/watcher-guard-' + [guid]::NewGuid().ToString('N'))
$env:DT_MODEL_ROUTER_STATE = $scratch
$script:percent = 99
function Get-RouterCodexUsage { [pscustomobject]@{ used_percent=$script:percent; resets_at_utc=[datetimeoffset]::UtcNow.AddHours(1).ToString('o') } }
function Get-RouterClaudeUsage { Get-RouterCodexUsage }
$passed = 0; $failed = 0
try {
    New-Item -ItemType Directory -Path $scratch -Force | Out-Null
    $statePath = Join-Path $scratch 'build-state.md'
    [IO.File]::WriteAllText($statePath, 'isolated fixture')
    $entry = [pscustomobject]@{run_folder=$scratch;build_state_path=$statePath;managed=$true}
    $saved = [pscustomobject]@{type='deferred';trigger_seq=1;reason='claude and codex blocked: saved quota';resume_after_utc=[datetimeoffset]::UtcNow.AddHours(3).ToString('o')}
    [IO.File]::WriteAllText((Join-Path $scratch 'launches.jsonl'), ($saved | ConvertTo-Json -Compress))
    foreach ($case in 'none','active','expired','refusal','incident','other-deferral') {
        # Save the quota row first, then introduce a new grant without changing it.
        $grants = if ($case -eq 'none') { @() } else { @([pscustomobject]@{vendor='codex';expires_at_utc=[datetimeoffset]::UtcNow.AddHours($(if ($case -eq 'expired') {-1} else {1})).ToString('o')}) }
        Write-RouterJsonAtomic -Path (Join-Path $scratch 'guard-override.json') -Value ([pscustomobject]@{grants=$grants})
        $blocks = if ($case -eq 'refusal') { @([pscustomobject]@{vendor='codex';reason='actual vendor limit refusal';reset_at_utc=[datetimeoffset]::UtcNow.AddHours(1).ToString('o')}) } elseif ($case -eq 'incident') { @([pscustomobject]@{vendor='codex';reason='vendor_incident'}) } else { @() }
        Write-RouterJsonAtomic -Path (Join-Path $scratch 'vendor-blocks.json') -Value @($blocks | Where-Object { $null -ne $_ })
        $saved.reason = if ($case -eq 'other-deferral') {'operator wait'} else {'claude and codex blocked: saved quota'}
        [IO.File]::WriteAllText((Join-Path $scratch 'launches.jsonl'), ($saved | ConvertTo-Json -Compress))
        $actual = Get-WatcherDecision -Entry $entry -NowUtc ([datetime]::UtcNow)
        $expected = if ($case -eq 'active') {'launch'} else {'none'}
        if ($actual.action -eq $expected) { $passed++; "PASS: persisted deferral $case" }
        else { $failed++; "FAIL: persisted deferral $case expected $expected got $($actual.action)" }
    }
    foreach ($vendor in 'codex','claude') {
        foreach ($case in 'none','active','expired','refusal','ceiling') {
            $script:percent = if ($case -eq 'ceiling') { 100 } else { 99 }
            $grants = if ($case -eq 'none') { @() } else { @([pscustomobject]@{ vendor=$vendor; expires_at_utc=[datetimeoffset]::UtcNow.AddHours($(if ($case -eq 'expired') { -1 } else { 1 })).ToString('o') }) }
            Write-RouterJsonAtomic -Path (Join-Path (Get-RouterStateDir) 'guard-override.json') -Value ([pscustomobject]@{grants=$grants})
            if ($case -eq 'none') { Remove-Item -LiteralPath (Join-Path $scratch 'guard-override.json') }
            $blocks = if ($case -eq 'refusal') { @([pscustomobject]@{vendor=$vendor; reason='actual vendor limit refusal'; reset_at_utc=[datetimeoffset]::UtcNow.AddHours(1).ToString('o')}) } else { @() }
            Write-RouterJsonAtomic -Path (Join-Path $scratch 'vendor-blocks.json') -Value @($blocks | Where-Object { $null -ne $_ })
            $actual = Get-WatcherVendorState -Vendor $vendor
            $expected = $case -ne 'active'
            if ($actual.blocked -eq $expected) { $passed++; "PASS: $vendor $case" }
            else { $failed++; "FAIL: $vendor $case expected blocked=$expected; got $($actual.blocked)" }
        }
    }
} finally {
    foreach ($name in $prior.Keys) { [Environment]::SetEnvironmentVariable($name, $prior[$name]) }
    Remove-Item -LiteralPath $scratch -Recurse -Force
}
"SUMMARY: $passed passed, $failed failed"
if ($failed) { exit 1 }
