#Requires -Version 7.0
# Model-free dt-build watcher. The dt-build-watcher scheduled task runs it every 2 minutes through
# run-hidden.vbs. For each registered run it reconciles the ledger, retries undelivered stop and approval
# DMs, then relaunches a managed coordinator only when the run is runnable, has an event past its cursor,
# and has no coordinator: none ever started, a managed lease is released, its watcher-launched coordinator is provably gone, or
# any coordinator (hand-started too) released the run with a context_rotation handoff (the run is then adopted as managed). It never
# grants approvals and never changes run_status except to awaiting_danny after repeated failed launches.
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'dt-job.ps1')
$watcherSkillRoot = Split-Path -Parent $PSScriptRoot
$watcherResolvedSkillRoot = (Get-Item -LiteralPath $watcherSkillRoot).ResolveLinkTarget($true)
if ($watcherResolvedSkillRoot) { $watcherSkillRoot = $watcherResolvedSkillRoot.FullName }
$watcherRepoRoot = Split-Path -Parent (Split-Path -Parent $watcherSkillRoot)
. (Join-Path $watcherRepoRoot 'scripts/model-router/vendor-limits.ps1')

$script:WatcherDtJob = Join-Path $PSScriptRoot 'dt-job.ps1'
$script:WatcherLauncher = if ($env:DT_BUILD_COORDINATOR_LAUNCHER) { $env:DT_BUILD_COORDINATOR_LAUNCHER } else { Join-Path $PSScriptRoot 'launch-managed-coordinator.ps1' }
$script:WatcherVendorLimits = if ($env:DT_BUILD_VENDOR_LIMITS_SCRIPT) { $env:DT_BUILD_VENDOR_LIMITS_SCRIPT } else { Join-Path $watcherRepoRoot 'scripts/model-router/vendor-limits.ps1' }
# A launch that exits without consuming its trigger is retried 2, 10, then 30 minutes after the
# previous attempt; when the last retry also fails, the run stops for Danny.
$script:WatcherRetryDelaysMin = @(2, 10, 30)
$script:WatcherMaxAttempts = $script:WatcherRetryDelaysMin.Count + 1
# Only launches without a ledger-proven productive predecessor spend the thrash budget.
$script:WatcherRunLaunchCap = 6
$script:WatcherConsecutiveThrashLaunches = 2
$script:WatcherAbsoluteLaunchCap = 30
$script:WatcherRunLaunchWindowMin = 60
$script:WatcherCapacityDelaysMin = @(5, 10, 20)
$script:WatcherCapacityWaitMin = 35

function Test-WatcherCapacityLaunch {
    param([string]$RunFolder, $Launch)
    $hasCoordinatorId = $Launch.PSObject.Properties['coordinator_id'] -and $Launch.coordinator_id
    if ($hasCoordinatorId) {
        $receipt = Join-Path $RunFolder "coordinator-$($Launch.coordinator_id).exit.json"
        if (Test-Path -LiteralPath $receipt) {
            try {
                $exitRecord = Read-DtJobText -Path $receipt | ConvertFrom-Json
                if ($null -ne $exitRecord -and $exitRecord.PSObject.Properties['coordinator_id'] -and $exitRecord.coordinator_id -ceq $Launch.coordinator_id) {
                    return ($exitRecord.PSObject.Properties['failure_category'] -and $exitRecord.failure_category -eq 'capacity' -and
                        $exitRecord.PSObject.Properties['exit_code'] -and $null -ne $exitRecord.exit_code -and $exitRecord.exit_code -ne 0)
                }
            } catch { } # A partial receipt falls back to the refusal stream.
        }
    }
    if ($Launch.PSObject.Properties['failure_category'] -and $Launch.failure_category -eq 'capacity') { return $true }
    if (-not $hasCoordinatorId) { return $false }
    $log = Join-Path $RunFolder "coordinator-$($Launch.coordinator_id).log"
    if (-not (Test-Path -LiteralPath $log -PathType Leaf)) { return $false }
    # A coordinator killed by a host restart leaves no receipt; that is not a vendor refusal (2026-10-14).
    $bootUtc = Get-WatcherBootTimeUtc
    if ((Get-Item -LiteralPath $log).LastWriteTimeUtc -lt $bootUtc) { return $false }
    # The launcher merges plain CLI output and stderr without structured events, so refusal fields cannot be isolated reliably.
    # A real refusal ends the stream; capacity text quoted earlier (build notes, evidence reads) does not count.
    $tail = @((Read-DtJobText -Path $log) -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -Last $script:WatcherCapacityTailLines) -join "`n"
    return $tail -match '(?i)Selected model is at capacity|(?:model|server) is (?:currently )?(?:at capacity|overloaded)|overloaded_error|insufficient model capacity'
}
# Lines at the end of a coordinator log that may carry its capacity refusal.
$script:WatcherCapacityTailLines = 40

function Get-WatcherBootTimeUtc {
    # DT_TEST_BOOT_UTC pins the boot time for fixtures.
    if ($env:DT_TEST_BOOT_UTC) { return [DateTime]::Parse($env:DT_TEST_BOOT_UTC, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal) }
    return [DateTime]::UtcNow.AddMilliseconds(-[Environment]::TickCount64)
}
# One retry of a failed registry read, this long after the first attempt, before it counts as an error.
$script:WatcherRegistryRetryMs = 500
# The same step error on this many consecutive ticks of a run sends Danny one DM.
$script:WatcherStepErrorRepeatTicks = 3
# A Codex coordinator with trusted context hooks hands off itself; the watcher ends it only this far
# past its hard limit, or after this long past it.
$script:WatcherBackstopTokens = 30000
# The backstop never reaches past this total, so the kill lands before Codex compacts (800k).
$script:WatcherBackstopCeiling = 790000
$script:WatcherBackstopMinutes = 10

function Test-WatcherCoordinatorHooks {
    # True when the launcher recorded that this coordinator's context hooks were trusted at launch.
    param([Parameter(Mandatory)][string]$RunFolder, [Parameter(Mandatory)][string]$CoordinatorId)
    $log = Join-Path $RunFolder "coordinator-$CoordinatorId.log"
    if (-not (Test-Path -LiteralPath $log)) { return $false }
    try {
        $stream = [System.IO.File]::Open($log, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
        try {
            $buffer = [byte[]]::new([math]::Min(4096, $stream.Length))
            [void]$stream.Read($buffer, 0, $buffer.Length)
        }
        finally { $stream.Dispose() }
        $head = [System.Text.Encoding]::UTF8.GetString($buffer)
        return ($head -match '(?m)^hook trust: \{"status":"ok"')
    }
    catch { return $false }
}

function Get-WatcherNow {
    if ($env:DT_BUILD_WATCHER_NOW_UTC) { return (ConvertTo-DtJobUtc $env:DT_BUILD_WATCHER_NOW_UTC) }
    return [DateTime]::UtcNow
}

function Get-WatcherLaunches {
    param([Parameter(Mandatory)][string]$RunFolder)
    $path = (Get-DtJobPaths -RunFolder $RunFolder).Launches
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($line in ((Read-DtJobText -Path $path) -split "\r?\n")) {
        if (-not $line.Trim()) { continue }
        try { $rows.Add(($line | ConvertFrom-Json -ErrorAction Stop)) } catch { }
    }
    return @($rows)
}

function Add-WatcherLaunch {
    param([Parameter(Mandatory)][string]$RunFolder, [Parameter(Mandatory)]$Record)
    $path = (Get-DtJobPaths -RunFolder $RunFolder).Launches
    [System.IO.File]::AppendAllText($path, (($Record | ConvertTo-Json -Compress) + "`n"), [System.Text.UTF8Encoding]::new($false))
}

function Get-WatcherCheckpointFingerprint {
    param([Parameter(Mandatory)][string]$BuildStatePath)
    if (-not (Test-Path -LiteralPath $BuildStatePath -PathType Leaf)) { return $null }
    try {
        $text = Read-DtJobText -Path $BuildStatePath
        $section = [regex]::Match($text, '(?ms)^## Next step[ \t]*(?:\r?\n|\z).*?(?=^## |\z)')
        if ($section.Success) { $text = $section.Value.Trim() }
        else { return (Get-FileHash -LiteralPath $BuildStatePath -Algorithm SHA256).Hash.ToLowerInvariant() }
        return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($text))).ToLowerInvariant()
    }
    catch {
        try { return (Get-FileHash -LiteralPath $BuildStatePath -Algorithm SHA256).Hash.ToLowerInvariant() }
        catch { return $null }
    }
}

function Get-WatcherLastCommands {
    param([Parameter(Mandatory)][string]$RunFolder, [Parameter(Mandatory)][string]$CoordinatorId, [int]$Count = 5)
    $path = Join-Path $RunFolder "coordinator-$CoordinatorId.log"
    if (-not (Test-Path -LiteralPath $path) -or $Count -le 0) { return '' }
    try {
        $commands = [System.Collections.Generic.List[string]]::new()
        $pending = $false
        foreach ($line in ((ConvertTo-DtJobReadableText -Text (Read-DtJobText -Path $path)) -split '\r?\n')) {
            if ($line -match '^exec(?:\s|$)') { $pending = $true; continue }
            if ($pending -and $line.Trim()) {
                $command = $line.Trim()
                if ($command.Length -gt 160) { $command = $command.Substring(0, 157) + '...' }
                $commands.Add($command)
                $pending = $false
            }
        }
        return (@($commands | Select-Object -Last $Count) -join ' | ')
    }
    catch { return '' }
}

function Get-WatcherInteractiveDmSeq {
    # The trigger seq of the last delivered interactive DM, or $null when none was delivered.
    param([Parameter(Mandatory)][string]$RunFolder, [Parameter(Mandatory)][string]$RunId)
    $prefix = "dt-build:${RunId}:interactive:"
    $last = $null
    foreach ($row in (Get-DtJobNotifications -RunFolder $RunFolder)) {
        $key = [string]$row.key
        if (-not $key.StartsWith($prefix, [System.StringComparison]::Ordinal) -or -not (Test-DtJobNotificationDelivered $row)) { continue }
        $seq = [int64]0
        if ([int64]::TryParse($key.Substring($prefix.Length), [ref]$seq) -and ($null -eq $last -or $seq -gt $last)) { $last = $seq }
    }
    return $last
}

function Test-WatcherProductivePredecessor {
    # Old launch/event rows remain valid. New continuation rows also snapshot the consumed cursor.
    # No coordinator claim of progress is trusted: job events must fall inside this launch episode.
    param($Predecessor, $Successor, [object[]]$Events, [int64]$Cursor)
    if ($null -eq $Predecessor -or -not $Predecessor.PSObject.Properties['launcher_exit'] -or
        $null -eq $Predecessor.launcher_exit -or [int]$Predecessor.launcher_exit -ne 0) { return $false }
    $start = ConvertTo-DtJobUtc $Predecessor.launched_utc
    $end = ConvertTo-DtJobUtc $Successor.launched_utc
    $continuations = @($Events | Where-Object {
        $_.job_id -eq 'run' -and $_.type -eq 'continuation_requested' -and
        [int64]$_.seq -gt [int64]$Predecessor.trigger_seq -and
        [int64]$_.seq -le [int64]$Successor.trigger_seq -and
        (ConvertTo-DtJobUtc $_.ts_utc) -ge $start -and (ConvertTo-DtJobUtc $_.ts_utc) -le $end
    })
    if ($continuations.Count -eq 0) { return $false }
    # A detached job can complete after continuation and become the newer launch trigger.
    # Judge the predecessor's last continuation, not equality with that newer trigger.
    $continuation = @($continuations | Sort-Object { [int64]$_.seq })[-1]
    if (-not $continuation.PSObject.Properties['reason'] -or $continuation.reason -notin @('context_rotation', 'managed_start')) { return $false }
    $continued = ConvertTo-DtJobUtc $continuation.ts_utc
    if ($continued -lt $start -or $continued -gt $end -or
        [int64]$continuation.seq -le [int64]$Predecessor.trigger_seq) { return $false }
    if ($continuation.PSObject.Properties['requested_by'] -and $continuation.requested_by -and
        $continuation.requested_by -cne $Predecessor.coordinator_id) { return $false }
    $consumed = if ($continuation.PSObject.Properties['consumed_event_seq']) { [int64]$continuation.consumed_event_seq } else { $Cursor }
    if ($consumed -lt [int64]$Predecessor.trigger_seq) { return $false }
    foreach ($event in $Events) {
        if ($event.job_id -eq 'run' -or [int64]$event.seq -le [int64]$Predecessor.trigger_seq -or
            [int64]$event.seq -ge [int64]$continuation.seq) { continue }
        $at = ConvertTo-DtJobUtc $event.ts_utc
        if ($at -lt $start -or $at -gt $continued) { continue }
        if (($event.type -in @('launched', 'process_started', 'started') -and $event.status -eq 'running') -or
            ($event.type -in @('completed', 'failed', 'launch_failed') -and $event.status -in @('succeeded', 'failed'))) { return $true }
    }
    return $false
}

function Get-WatcherTaggedProcesses {
    # Linux only: every live process whose environment carries DT_BUILD_COORDINATOR_ID=<id>. The launcher
    # sets that tag for the coordinator wrapper, and claude/codex under it inherit it. When a coordinator is
    # killed on Linux its children are re-parented, so the parent-pid walk in Get-WatcherDescendantProcesses
    # misses them; the tag does not. Job processes (DT_JOB_ID) are never part of a coordinator tree, since
    # running jobs survive a rotation, and the watcher's own process is skipped. /proc/<pid>/environ is
    # readable only for this user's processes, which is every process a coordinator can start.
    param([Parameter(Mandatory)][string]$CoordinatorId)
    if (-not $IsLinux -or -not (Test-Path -LiteralPath '/proc' -PathType Container)) { return @() }
    $tag = "DT_BUILD_COORDINATOR_ID=$CoordinatorId"
    $found = [System.Collections.Generic.List[object]]::new()
    foreach ($dir in [System.IO.Directory]::GetDirectories('/proc')) {
        $name = [System.IO.Path]::GetFileName($dir)
        if ($name -notmatch '^\d+$' -or [int]$name -eq $PID) { continue }
        $entries = $null
        try { $entries = [System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes("$dir/environ")).Split([char]0) }
        catch { continue }
        if ($entries -cnotcontains $tag) { continue }
        if (@($entries | Where-Object { $_.StartsWith('DT_JOB_ID=', [System.StringComparison]::Ordinal) }).Count -gt 0) { continue }
        $start = Get-DtJobProcessStartUtc -ProcessId ([int]$name)
        if ($start) { $found.Add([pscustomobject]@{ pid = [int]$name; start_utc = $start }) }
    }
    return @($found)
}

function Test-WatcherRotationHandoff {
    # True when the lease holder released the run and the newest run-level request past the cursor is a
    # context_rotation continuation from that holder (or unnamed): a handoff the watcher picks up whoever
    # launched the coordinator that wrote it.
    param([Parameter(Mandatory)][string]$RunFolder, $Lease, [int64]$Cursor)
    if ($null -eq $Lease -or -not ($Lease.PSObject.Properties['released_utc'] -and $Lease.released_utc)) { return $false }
    $last = @(Get-DtJobEvents -RunFolder $RunFolder | Where-Object { $_.job_id -eq 'run' -and $_.type -eq 'continuation_requested' } | Sort-Object { [int64]$_.seq } | Select-Object -Last 1)
    if ($last.Count -eq 0 -or [int64]$last[0].seq -le $Cursor) { return $false }
    if (-not $last[0].PSObject.Properties['reason'] -or [string]$last[0].reason -cne 'context_rotation') { return $false }
    if ($last[0].PSObject.Properties['requested_by'] -and $last[0].requested_by -and [string]$last[0].requested_by -cne [string]$Lease.coordinator_id) { return $false }
    return $true
}

# An operator note matching this keeps a run's coordinator handoffs manual: the watcher DMs instead of relaunching.
$script:WatcherManualNotePattern = '(?i)\b(?:manual(?:ly)?\s+(?:relaunch|resume|restart|continu\w*)|relaunch\s*[:=]\s*manual|no\s+auto(?:matic)?[\s-]*relaunch)'

function Test-WatcherManualRelaunchNote {
    param([Parameter(Mandatory)][string]$RunFolder)
    return (@(Get-DtJobOperatorNotes -RunFolder $RunFolder | Where-Object { [string]$_.text -match $script:WatcherManualNotePattern }).Count -gt 0)
}

function Set-WatcherRunManaged {
    # Adopts a run whose hand-started coordinator rotated: its registration becomes managed, so the relaunched
    # coordinator's read-resume-record check and every later rotation follow the managed rules.
    param([Parameter(Mandatory)][string]$RunFolder, [Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][DateTime]$NowUtc)
    Invoke-DtJobRegistryLocked -Body {
        $runs = @(Get-DtJobRegistryRuns)
        foreach ($run in $runs) {
            if (-not (Test-DtPathEqual ([string]$run.run_folder) $RunFolder)) { continue }
            $run | Add-Member -NotePropertyName managed -NotePropertyValue $true -Force
            $run | Add-Member -NotePropertyName adopted_utc -NotePropertyValue $NowUtc.ToString('o') -Force
            $run | Add-Member -NotePropertyName adopted_reason -NotePropertyValue $Reason -Force
        }
        Save-DtJobRegistryRuns -Runs $runs
    } | Out-Null
}

function Get-WatcherDecision {
    # Pure read: what this tick should do for one run. Called once unlocked and again under the coordinator lock.
    param([Parameter(Mandatory)]$Entry, [Parameter(Mandatory)][DateTime]$NowUtc)
    $folder = [string]$Entry.run_folder
    $statePath = [string]$Entry.build_state_path
    if (-not (Test-Path -LiteralPath $statePath)) { return [pscustomobject]@{ action = 'none'; detail = 'build state missing' } }
    # A rotation kill that left a survivor holds the run until every survivor is gone, so no second
    # coordinator starts beside it; only the rotation step's episode check removes the file.
    if (Test-Path -LiteralPath (Get-DtJobPaths -RunFolder $folder).KillFailed) { return [pscustomobject]@{ action = 'none'; detail = 'rotation kill failed; a survivor still holds the run' } }
    $state = Get-DtJobRunState -BuildStatePath $statePath
    if ($state.run_status -ne 'runnable') { return [pscustomobject]@{ action = 'none'; detail = "run_status $($state.run_status)" } }
    $trigger = Get-WatcherTriggerSeq -RunFolder $folder
    if ($trigger -le $state.last_consumed_event_seq) { return [pscustomobject]@{ action = 'none'; detail = 'no unconsumed event' } }
    $managed = [bool]$Entry.managed
    $lease = Get-DtJobLease -RunFolder $folder
    # A context-rotation handoff is relaunched whoever started the coordinator that wrote it (CC v2.1, Nov 22:
    # a hand-started run sat idle ~45 minutes after a rotation). The run is adopted as managed at launch.
    # An operator note asking for manual relaunch keeps the old behaviour: Danny is told instead.
    $adopt = $false
    if (-not $managed -and (Test-WatcherRotationHandoff -RunFolder $folder -Lease $lease -Cursor $state.last_consumed_event_seq) -and
        -not (Test-WatcherManualRelaunchNote -RunFolder $folder)) { $managed = $true; $adopt = $true }
    if ($null -eq $lease -or ($managed -and $lease.PSObject.Properties['released_utc'] -and $lease.released_utc)) {
        # A missing or released managed lease has no live coordinator, so normal launch rules apply.
        if (-not $managed) { return [pscustomobject]@{ action = 'none'; detail = 'no coordinator lease' } }
        # A watcher-launched coordinator that released its lease may still be in its final turn: relaunch only once its PID is gone.
        if ($null -ne $lease -and $lease.launched_by -eq 'watcher') {
            $releasedStart = if ($lease.PSObject.Properties['pid_start_utc']) { $lease.pid_start_utc } else { $null }
            if ($lease.pid -and (Test-DtJobProcessIdentity $lease.pid $releasedStart)) { return [pscustomobject]@{ action = 'none'; detail = 'released coordinator process still alive' } }
            # On Linux a survivor re-parented away from the wrapper still carries the coordinator's tag.
            if (@(Get-WatcherTaggedProcesses -CoordinatorId ([string]$lease.coordinator_id)).Count -gt 0) { return [pscustomobject]@{ action = 'none'; detail = 'released coordinator still has live processes' } }
        }
    }
    elseif ($lease.launched_by -eq 'interactive') {
        if (-not (Test-DtJobLeaseExpired $lease $NowUtc)) { return [pscustomobject]@{ action = 'none'; detail = 'coordinator lease live' } }
        # One DM per waiting period: the next one only after the cursor passes the event behind the last one.
        $dmSeq = Get-WatcherInteractiveDmSeq -RunFolder $folder -RunId ([string]$Entry.run_id)
        if ($null -ne $dmSeq -and $state.last_consumed_event_seq -lt $dmSeq) { return [pscustomobject]@{ action = 'none'; detail = "interactive coordinator already told about event $dmSeq" } }
        return [pscustomobject]@{ action = 'notify_interactive'; trigger_seq = $trigger; detail = 'interactive coordinator idle' }
    }
    elseif ($lease.launched_by -ne 'watcher') { return [pscustomobject]@{ action = 'none'; detail = 'unknown coordinator kind' } }
    else {
        if (-not $managed) { return [pscustomobject]@{ action = 'none'; detail = 'run is not managed' } }
        $pidStart = if ($lease.PSObject.Properties['pid_start_utc']) { $lease.pid_start_utc } else { $null }
        $starting = (Test-DtJobLeaseStarting $lease $NowUtc)
        if (Test-DtJobProcessIdentity $lease.pid $pidStart) { return [pscustomobject]@{ action = 'none'; detail = $(if ($starting) { 'coordinator starting' } else { 'coordinator process alive' }) } }
        # The launcher holds the lease before it records the child's pid: still booting, not missing.
        if (-not $lease.pid -and $starting) { return [pscustomobject]@{ action = 'none'; detail = 'coordinator starting' } }
        if (@(Get-WatcherTaggedProcesses -CoordinatorId ([string]$lease.coordinator_id)).Count -gt 0) { return [pscustomobject]@{ action = 'none'; detail = 'coordinator processes still alive' } }
        # A provably dead watcher-launched coordinator is not waited out to its lease expiry.
        if (-not (Test-DtJobLeaseHolderGone $lease) -and -not (Test-DtJobLeaseExpired $lease $NowUtc)) { return [pscustomobject]@{ action = 'none'; detail = 'coordinator lease live' } }
    }

    $rows = @(Get-WatcherLaunches -RunFolder $folder)
    # Detached vendor exits are visible in the stream only after the PID is gone (checked above).
    # Normalize historical launches too. Capacity episodes have a separate bounded wait budget.
    $lastStop = -1
    for ($i = 0; $i -lt $rows.Count; $i++) { if ($rows[$i].type -in @('stopped', 'rearmed')) { $lastStop = $i } }
    $episode = @($rows | Select-Object -Skip ($lastStop + 1) | Where-Object { $_.type -eq 'launch' })
    $capacity = @()
    foreach ($launch in $episode) {
        if (Test-WatcherCapacityLaunch -RunFolder $folder -Launch $launch) { $capacity += $launch }
        else { $capacity = @() }
    }
    if ($capacity.Count) {
        $first = ConvertTo-DtJobUtc $capacity[0].launched_utc
        if ($capacity.Count -gt $script:WatcherCapacityDelaysMin.Count -or $NowUtc -ge $first.AddMinutes($script:WatcherCapacityWaitMin)) {
            return [pscustomobject]@{ action = 'stop'; stop_kind = 'capacity'; trigger_seq = $trigger; detail = "vendor capacity refused $($capacity.Count) launches; bounded capacity wait is $($script:WatcherCapacityWaitMin) minutes" }
        }
        $due = (ConvertTo-DtJobUtc $capacity[-1].launched_utc).AddMinutes($script:WatcherCapacityDelaysMin[$capacity.Count - 1])
        if ($NowUtc -lt $due) { return [pscustomobject]@{ action = 'none'; detail = "capacity backoff: $(Format-RouterResumeAfterEt -AtUtc ([datetimeoffset]$due) -Source recheck)" } }
    }
    $rows = @($rows | Where-Object { $_.type -ne 'launch' -or -not (Test-WatcherCapacityLaunch -RunFolder $folder -Launch $_) })
    $history = @($rows | Where-Object { [int64]$_.trigger_seq -eq $trigger })
    $attempts = @($history | Where-Object { $_.type -eq 'launch' })
    if ($attempts.Count -ge $script:WatcherMaxAttempts) {
        if (@($history | Where-Object { $_.type -eq 'stopped' }).Count -gt 0) { return [pscustomobject]@{ action = 'none'; detail = 'stopped after failed launches' } }
        return [pscustomobject]@{ action = 'stop'; stop_kind = 'retries'; trigger_seq = $trigger; detail = "$($attempts.Count) launches did not consume trigger $trigger" }
    }
    if ($attempts.Count -gt 0) {
        $delayMin = $script:WatcherRetryDelaysMin[$attempts.Count - 1]
        $due = (ConvertTo-DtJobUtc $attempts[-1].launched_utc).AddMinutes($delayMin)
        if ($NowUtc -lt $due) { return [pscustomobject]@{ action = 'none'; detail = "retry: $(Format-RouterResumeAfterEt -AtUtc ([datetimeoffset]$due) -Source recheck)" } }
    }
    $deferred = @($rows | Where-Object { $_.type -eq 'deferred' } | Select-Object -Last 1)
    if ($deferred.Count -gt 0 -and $deferred[0].resume_after_utc -and $NowUtc -lt (ConvertTo-DtJobUtc $deferred[0].resume_after_utc)) {
        # Historical quota rows have no kind field. Recognize the producer's prefix,
        # then revalidate: a later host grant or recovered vendor can lift the wait.
        # Other deferrals keep their deadline; shared policy retains refusals/incidents.
        $quota = [string]$deferred[0].reason -match '^(claude and codex|codex and claude) blocked: '
        $hold = -not $quota
        if ($quota) {
            $claude = Get-WatcherVendorState -Vendor claude
            $codex = Get-WatcherVendorState -Vendor codex
            $hold = $claude.blocked -and $codex.blocked
        }
        if ($hold) {
            return [pscustomobject]@{ action = 'none'; detail = "$($deferred[0].reason); $(Format-RouterResumeAfterEt -AtUtc ([datetimeoffset](ConvertTo-DtJobUtc $deferred[0].resume_after_utc)) -Source usage-reset)" }
        }
    }
    # Run-wide cap, counted from the last stop (or the re-arm a resume left when it beat a cap stop),
    # so that resume re-arms the run.
    $lastStop = -1
    for ($i = 0; $i -lt $rows.Count; $i++) { if (@('stopped', 'rearmed') -contains $rows[$i].type) { $lastStop = $i } }
    $windowStart = $NowUtc.AddMinutes(-$script:WatcherRunLaunchWindowMin)
    $launches = @($rows | Select-Object -Skip ($lastStop + 1) | Where-Object { $_.type -eq 'launch' })
    $recent = @($launches | Where-Object { (ConvertTo-DtJobUtc $_.launched_utc) -gt $windowStart })
    if ($recent.Count -ge $script:WatcherAbsoluteLaunchCap) {
        return [pscustomobject]@{ action = 'stop'; stop_kind = 'ceiling'; trigger_seq = $trigger; detail = "absolute safety ceiling: $($recent.Count) launches in the last $($script:WatcherRunLaunchWindowMin) minutes, including productive rotations" }
    }
    $events = @(Get-DtJobEvents -RunFolder $folder)
    $fingerprint = Get-WatcherCheckpointFingerprint -BuildStatePath $statePath
    if ($fingerprint -and $launches.Count -ge $script:WatcherConsecutiveThrashLaunches) {
        $consecutive = $true
        $start = $launches.Count - $script:WatcherConsecutiveThrashLaunches
        for ($i = $start; $i -lt $launches.Count; $i++) {
            $successor = if ($i + 1 -lt $launches.Count) { $launches[$i + 1] } else { [pscustomobject]@{ launched_utc = $NowUtc.ToString('o'); trigger_seq = $trigger } }
            if (-not $launches[$i].PSObject.Properties['checkpoint_sha256'] -or
                $launches[$i].checkpoint_sha256 -cne $fingerprint -or
                (Test-WatcherProductivePredecessor -Predecessor $launches[$i] -Successor $successor -Events $events -Cursor $state.last_consumed_event_seq)) { $consecutive = $false; break }
        }
        if ($consecutive) {
            $ids = @($launches | Select-Object -Last $script:WatcherConsecutiveThrashLaunches | ForEach-Object { [string]$_.coordinator_id })
            $prefix = $fingerprint.Substring(0, 12)
            return [pscustomobject]@{ action = 'stop'; stop_kind = 'thrash'; trigger_seq = $trigger; coordinator_ids = $ids; checkpoint_prefix = $prefix; detail = "$($ids.Count) consecutive thrash launches on checkpoint $prefix ($($ids -join ', '))" }
        }
    }
    $thrash = 0
    for ($i = 0; $i -lt $launches.Count; $i++) {
        if ((ConvertTo-DtJobUtc $launches[$i].launched_utc) -le $windowStart) { continue }
        $predecessor = if ($i -gt 0) { $launches[$i - 1] } else { $null }
        if (-not (Test-WatcherProductivePredecessor -Predecessor $predecessor -Successor $launches[$i] -Events $events -Cursor $state.last_consumed_event_seq)) { $thrash++ }
    }
    if ($thrash -ge $script:WatcherRunLaunchCap) {
        return [pscustomobject]@{ action = 'stop'; stop_kind = 'cap'; trigger_seq = $trigger; detail = "thrash: $thrash launches without a ledger-proven productive predecessor in the last $($script:WatcherRunLaunchWindowMin) minutes" }
    }
    return [pscustomobject]@{ action = 'launch'; trigger_seq = $trigger; attempt = $attempts.Count + 1; adopt = $adopt; detail = $(if ($adopt) { "trigger $trigger; context rotation of a hand-started coordinator" } else { "trigger $trigger" }) }
}

function Get-WatcherTriggerSeq {
    param([Parameter(Mandatory)][string]$RunFolder)
    $max = [int64]0
    foreach ($event in (Get-DtJobEvents -RunFolder $RunFolder)) {
        $actionable = if ($event.job_id -eq 'run') { $event.type -in @('continuation_requested', 'awaiting_danny', 'finished') }
        else { $event.type -eq 'job_stalled' -or $event.status -in @('succeeded', 'failed', 'timeout', 'orphaned', 'cancelled', 'blocked') }
        if ($actionable -and [int64]$event.seq -gt $max) { $max = [int64]$event.seq }
    }
    return $max
}

function Get-WatcherVendorState {
    # A failed limits read counts as not blocked: the pinned host is tried rather than stalling the run.
    param([Parameter(Mandatory)][string]$Vendor)
    try {
        if (-not $env:DT_BUILD_VENDOR_LIMITS_SCRIPT) {
            # Use dispatch's shared policy directly: host grants lift only usage guards;
            # recorded vendor refusals and incidents remain blocking.
            $blocked = Get-RouterVendorBlocked -Vendor $Vendor
            $usage = if ($Vendor -eq 'codex') { Get-RouterCodexUsage } else { Get-RouterClaudeUsage }
            return [pscustomobject]@{ blocked = $blocked; resets_at_utc = $(if ($usage) { $usage.resets_at_utc } else { $null }); usage = (Format-RouterUsageMessage -Vendor $Vendor -Usage $usage) }
        }
        $raw = & pwsh -NoProfile -NonInteractive -File $script:WatcherVendorLimits -Vendor $Vendor -Json 2>$null
        $parsed = (@($raw) | Where-Object { $_ } | Select-Object -Last 1) | ConvertFrom-Json
        $usage = if ($parsed.PSObject.Properties['used_percent']) { $parsed } else { $null }
        return [pscustomobject]@{ blocked = [bool]$parsed.blocked; resets_at_utc = $parsed.resets_at_utc; usage = (Format-RouterUsageMessage -Vendor $Vendor -Usage $usage) }
    }
    catch { return [pscustomobject]@{ blocked = $false; resets_at_utc = $null; usage = (Format-RouterUsageMessage -Vendor $Vendor -Usage $null) } }
}

function Update-WatcherContextWall {
    # Before each launch: when the previous coordinator used up its working room (past its soft limit)
    # without starting a single job, record the files whose reads filled it in context-wall.json. The next
    # coordinator sees them in its resume record, and the PreToolUse hook sends those reads to a worker.
    # A previous coordinator that started a job, or stayed under its limit, clears the record.
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][DateTime]$NowUtc)
    $path = (Get-DtJobPaths -RunFolder $Folder).ContextWall
    $clear = { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue } }
    try {
        $previous = @(Get-WatcherLaunches -RunFolder $Folder | Where-Object { $_.type -eq 'launch' -and $_.coordinator_id } | Select-Object -Last 1)
        if ($previous.Count -eq 0) { return }
        $previous = $previous[0]
        $baseline = (Get-DtJobContextBaselines -RunFolder $Folder).coordinators.PSObject.Properties[[string]$previous.coordinator_id]
        $since = ConvertTo-DtJobUtc $previous.launched_utc
        $preBootstrap = $null -eq $baseline -or -not $baseline.Value.transcript_path -or $null -eq $baseline.Value.baseline_tokens
        if ($preBootstrap) {
            $hostName = if ($previous.PSObject.Properties['host']) { [string]$previous.host } else { 'codex' }
            $registration = @(Get-DtJobRegistryRuns | Where-Object { Test-DtCtxSamePath ([string]$_.run_folder) $Folder } | Select-Object -First 1)
            if (-not $registration.Count) { return }
            $transcript = Find-DtCtxTranscript -TranscriptHost $hostName -Cwd (Split-Path -Parent ([string]$registration[0].build_state_path)) -CoordinatorId ([string]$previous.coordinator_id) -SinceUtc $since
            # Discovery never establishes session authority. Require the unique launch id in the
            # transcript prompt, and only measure evidence at/after launch.
            $entry = [pscustomobject]@{ transcript_path = $transcript; host = $hostName; baseline_tokens = $null }
        }
        else { $entry = $baseline.Value }
        $started = @(Get-DtJobEvents -RunFolder $Folder | Where-Object {
            $_.job_id -ne 'run' -and $_.type -in @('launched', 'process_started', 'started') -and
            (ConvertTo-DtJobUtc $_.ts_utc) -ge $since -and (ConvertTo-DtJobUtc $_.ts_utc) -le $NowUtc })
        if ($started.Count -gt 0) { & $clear; return }
        $transcriptHost = if ($entry.PSObject.Properties['host'] -and $entry.host) { [string]$entry.host } else { 'claude' }
        $tokens = Get-DtCtxTokens -TranscriptHost $transcriptHost -TranscriptPath ([string]$entry.transcript_path)
        if ($null -eq $tokens) { return } # No usage evidence (e.g. capacity refusal) must not erase a prior wall.
        $report = Get-DtCtxState -Tokens $tokens -Baseline $entry.baseline_tokens -TranscriptHost $transcriptHost
        if ($report.state -eq 'ok') { & $clear; return }
        $marked = if ($entry.PSObject.Properties['marked_utc'] -and $entry.marked_utc) { ConvertTo-DtJobUtc $entry.marked_utc } else { $since }
        $reads = @(Get-DtCtxHeavyReads -TranscriptPath ([string]$entry.transcript_path) -SinceUtc $marked -Top 1000)
        # Consecutive walls keep every earlier heavy file: the coordinator before may have hit a different one.
        $prior = $null
        if (Test-Path -LiteralPath $path) { try { $prior = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json } catch { $prior = $null } }
        $merged = [ordered]@{}
        foreach ($read in @($reads) + @(if ($null -ne $prior -and $prior.PSObject.Properties['reads']) { @($prior.reads) })) {
            if ($null -eq $read) { continue }
            $key = ConvertTo-DtCtxPathKey ([string]$read.path)
            if (-not $merged.Contains($key)) { $merged[$key] = [pscustomobject][ordered]@{ path = [string]$read.path; reads = [int]$read.reads; chars = [long]$read.chars } }
        }
        $coordinators = @(@(if ($null -ne $prior -and $prior.PSObject.Properties['coordinators']) { @($prior.coordinators) }) + @([string]$previous.coordinator_id) | Select-Object -Unique)
        $record = [ordered]@{
            coordinator_id = [string]$previous.coordinator_id; coordinators = $coordinators; recorded_utc = $NowUtc.ToString('o')
            tokens = $tokens; baseline = $entry.baseline_tokens; pre_bootstrap = $preBootstrap; since_utc = $since.ToString('o'); soft = $report.soft
            reads = @($merged.Values)
        }
        Write-DtJobAtomic -Path $path -Content ($record | ConvertTo-Json -Depth 6)
    }
    catch { }
}

function Invoke-WatcherLaunch {
    param([Parameter(Mandatory)]$Entry, [Parameter(Mandatory)]$Decision, [Parameter(Mandatory)][DateTime]$NowUtc)
    $folder = [string]$Entry.run_folder
    Update-WatcherContextWall -Folder $folder -NowUtc $NowUtc
    $pinned = [string]$Entry.pinned_host
    $other = if ($pinned -eq 'claude') { 'codex' } else { 'claude' }
    $chosen = $pinned
    $pinnedState = Get-WatcherVendorState -Vendor $pinned
    if ($pinnedState.blocked) {
        $otherState = Get-WatcherVendorState -Vendor $other
        if ($otherState.blocked) {
            $resets = @(@($pinnedState.resets_at_utc, $otherState.resets_at_utc) | Where-Object { $_ } | ForEach-Object { ConvertTo-DtJobUtc $_ } | Sort-Object)
            $resumeAfter = if ($resets.Count -gt 0) { $resets[0] } else { $null }
            $reason = "$pinned and $other blocked: $($pinnedState.usage); $($otherState.usage)"
            # Record the block once; a new row only when the resume time or the reason changes.
            $last = @(Get-WatcherLaunches -RunFolder $folder | Where-Object { $_.type -eq 'deferred' } | Select-Object -Last 1)
            $lastResume = if ($last.Count -gt 0 -and $last[0].resume_after_utc) { (ConvertTo-DtJobUtc $last[0].resume_after_utc).Ticks } else { $null }
            $nextResume = if ($null -ne $resumeAfter) { $resumeAfter.Ticks } else { $null }
            if ($last.Count -eq 0 -or $lastResume -ne $nextResume -or [string]$last[0].reason -cne $reason) {
                Add-WatcherLaunch -RunFolder $folder -Record ([ordered]@{ type = 'deferred'; trigger_seq = $Decision.trigger_seq; resume_after_utc = $(if ($null -ne $resumeAfter) { $resumeAfter.ToString('o') } else { $null }); recorded_utc = $NowUtc.ToString('o'); reason = $reason })
            }
            if ($null -eq $resumeAfter) { return "deferred: $reason; no reset time reported" }
            return "deferred: $reason; $(Format-RouterResumeAfterEt -AtUtc ([datetimeoffset]$resumeAfter) -Source usage-reset)"
        }
        $chosen = $other
    }
    $adopted = ($Decision.PSObject.Properties['adopt'] -and [bool]$Decision.adopt)
    if ($adopted) { Set-WatcherRunManaged -RunFolder $folder -Reason "context_rotation of a hand-started coordinator (trigger $($Decision.trigger_seq))" -NowUtc $NowUtc }
    $coordinatorId = 'mc-{0}-{1}' -f $NowUtc.ToString('yyyyMMddHHmmss'), ([guid]::NewGuid().ToString('N').Substring(0, 6))
    $launcherExit = $null
    $checkpointFingerprint = Get-WatcherCheckpointFingerprint -BuildStatePath ([string]$Entry.build_state_path)
    # The launcher runs under this tick's coordinator.lock, so its lease acquire must not wait on that lock.
    $env:DT_BUILD_COORDINATOR_LOCK_HELD = $folder
    try {
        $launcherOutput = & pwsh -NoProfile -NonInteractive -File $script:WatcherLauncher -Host $chosen -RunId ([string]$Entry.run_id) -RunFolder $folder -BuildStatePath ([string]$Entry.build_state_path) -CoordinatorId $coordinatorId 2>&1
        $launcherExit = $LASTEXITCODE
        if ($launcherExit -ne 0) { [IO.File]::AppendAllText((Join-Path $folder "coordinator-$coordinatorId.log"), ($launcherOutput -join "`n") + "`n") }
    }
    catch { $launcherExit = -1 }
    finally { Remove-Item Env:DT_BUILD_COORDINATOR_LOCK_HELD -ErrorAction SilentlyContinue }
    $lease = Get-DtJobLease -RunFolder $folder
    $launchedPid = if ($null -ne $lease -and $lease.coordinator_id -eq $coordinatorId) { $lease.pid } else { $null }
    # Every attempt counts toward the retry schedule, including one whose launcher failed.
    Add-WatcherLaunch -RunFolder $folder -Record ([ordered]@{ type = 'launch'; trigger_seq = $Decision.trigger_seq; host = $chosen; attempt = $Decision.attempt; launched_utc = $NowUtc.ToString('o'); pid = $launchedPid; coordinator_id = $coordinatorId; launcher_exit = $launcherExit; checkpoint_sha256 = $checkpointFingerprint; adopted = $adopted })
    return "launched $chosen attempt $($Decision.attempt) as $coordinatorId$(if ($adopted) { ' (adopted a hand-started run after its context rotation)' })"
}

function Invoke-WatcherStop {
    param([Parameter(Mandatory)]$Entry, [Parameter(Mandatory)]$Decision, [Parameter(Mandatory)][DateTime]$NowUtc)
    $folder = [string]$Entry.run_folder
    # Recheck under the run lock: a resume or consume since the coordinator.lock recheck wins over the stop.
    $blocker = Invoke-DtJobLocked -RunFolder $folder -Action {
        $state = Get-DtJobRunState -BuildStatePath ([string]$Entry.build_state_path)
        if ($state.run_status -ne 'runnable') { return "run_status $($state.run_status)" }
        $last = Get-WatcherTriggerSeq -RunFolder $folder
        if ($last -ne $Decision.trigger_seq -or $state.last_consumed_event_seq -ge $Decision.trigger_seq) {
            # Danny's resume beat a cap stop: restart the cap window so the next tick does not stop the run again.
            $resumed = @(Get-DtJobEvents -RunFolder $folder | Where-Object { [int64]$_.seq -gt [int64]$Decision.trigger_seq -and $_.type -eq 'continuation_requested' -and $_.PSObject.Properties['reason'] -and $_.reason -eq 'resume' })
            if ($Decision.stop_kind -in @('cap', 'ceiling', 'thrash', 'capacity') -and $resumed.Count -gt 0) {
                Add-WatcherLaunch -RunFolder $folder -Record ([ordered]@{ type = 'rearmed'; trigger_seq = $Decision.trigger_seq; rearmed_utc = $NowUtc.ToString('o'); reason = "resume at event $($resumed[-1].seq) beat the cap stop" })
            }
            return "event $last, cursor $($state.last_consumed_event_seq)"
        }
        Set-DtJobRunState -BuildStatePath ([string]$Entry.build_state_path) -RunStatus 'awaiting_danny'
        return $null
    }
    if ($blocker) { return "changed under run lock: $blocker" }
    Add-WatcherLaunch -RunFolder $folder -Record ([ordered]@{ type = 'stopped'; trigger_seq = $Decision.trigger_seq; stopped_utc = $NowUtc.ToString('o'); reason = $Decision.stop_kind })
    $runId = [string]$Entry.run_id
    if ($Decision.stop_kind -eq 'capacity') {
        $text = "dt-build run $runId is paused because the vendor is at capacity: $($Decision.detail). Capacity refusals do not count as coordinator thrash. Evidence: $folder (launches.jsonl and coordinator logs). Retry with: /dt-build resume $runId"
        $key = "dt-build:${runId}:launch-capacity:$($Decision.trigger_seq)"
    }
    elseif ($Decision.stop_kind -eq 'thrash') {
        $ids = @($Decision.coordinator_ids)
        $lastId = $ids[-1]
        $commands = Get-WatcherLastCommands -RunFolder $folder -CoordinatorId $lastId -Count 5
        $prefix = "dt-build run $runId is paused: $($ids.Count) coordinators in a row ($($ids -join ', ')) made no progress on the same checkpoint next step ($($Decision.checkpoint_prefix)). Last commands of ${lastId}: "
        $suffix = ". Fix the next step in _build-state.md, then restart it with: /dt-build resume $runId"
        $limit = [math]::Max(0, 1499 - $prefix.Length - $suffix.Length)
        if ($commands.Length -gt $limit) { $commands = $commands.Substring(0, $limit) }
        $text = $prefix + $commands + $suffix
        $key = "dt-build:${runId}:launch-thrash:$($Decision.trigger_seq)"
    }
    elseif ($Decision.stop_kind -eq 'cap') {
        $text = "dt-build run $runId is paused for coordinator thrash: $($Decision.detail). Failed bootstraps, crashes, unconsumed triggers, and rotations with no new jobs count; productive rotations do not. Evidence is in $folder (launches.jsonl and jobs/events.jsonl). After checking, restart it with: /dt-build resume $runId"
        $key = "dt-build:${runId}:launch-cap:$($Decision.trigger_seq)"
    }
    elseif ($Decision.stop_kind -eq 'ceiling') {
        $text = "dt-build run $runId is paused at the absolute launch safety ceiling: $($Decision.detail). This ceiling includes healthy rotations and guards against a watcher bug; it is separate from the thrash cap. Evidence is in $folder (launches.jsonl and jobs/events.jsonl). After checking, restart it with: /dt-build resume $runId"
        $key = "dt-build:${runId}:launch-ceiling:$($Decision.trigger_seq)"
    }
    else {
        $text = "dt-build run $runId is paused for coordinator thrash: the watcher started a fresh coordinator $($script:WatcherMaxAttempts) times and none picked up the work (the same trigger remains unconsumed). Evidence is in $folder (launches.jsonl). After checking, restart it with: /dt-build resume $runId"
        $key = "dt-build:${runId}:launch-failed:$($Decision.trigger_seq)"
    }
    # A failed delivery stays pending and is retried on later ticks until it lands.
    $alert = Send-DtJobRunAlert -RunFolder $folder -Key $key -Message $text -RetryUntilDelivered
    return "stopped ($($Decision.stop_kind)); alert $alert"
}

function Write-WatcherKillHandoff {
    # Best-effort evidence only: a missing note must never hold up the continuation.
    param($Entry, [string]$CoordinatorId, [DateTime]$NowUtc, [long]$Tokens, [long]$HardLimit)
    try {
        $folder = [string]$Entry.run_folder
        $path = Join-Path $folder "coordinator-handoff-$CoordinatorId.md"
        if (Test-Path -LiteralPath $path) { return }
        $clip = { param([string]$Text, [int]$Limit) if ($Text.Length -le $Limit) { return $Text }; return $Text.Substring(0, $Limit - 15) + ' ...[truncated]' }
        $zone = $null
        foreach ($zoneId in @('Eastern Standard Time', 'America/New_York')) { try { $zone = [TimeZoneInfo]::FindSystemTimeZoneById($zoneId); break } catch { } }
        $time = { param($Value) if ($null -eq $Value) { return 'unknown' }; $utc = ConvertTo-DtJobUtc $Value; if ($zone) { return [TimeZoneInfo]::ConvertTimeFromUtc($utc, $zone).ToString('h:mm tt', [System.Globalization.CultureInfo]::InvariantCulture) + ' ET' }; return $utc.ToString('h:mm tt', [System.Globalization.CultureInfo]::InvariantCulture) + ' UTC' }
        $launch = @(Get-WatcherLaunches -RunFolder $folder | Where-Object { $_.type -eq 'launch' -and $_.coordinator_id -ceq $CoordinatorId } | Select-Object -Last 1)
        $launched = if ($launch.Count) { ConvertTo-DtJobUtc $launch[0].launched_utc } else { $null }
        # Without a launch row the episode cannot be attributed safely; leave its events out.
        $events = @(if ($null -ne $launched) { Get-DtJobEvents -RunFolder $folder | Where-Object { (ConvertTo-DtJobUtc $_.ts_utc) -ge $launched } })
        $jobs = @($events | Where-Object { $_.job_id -ne 'run' } | Group-Object -Property job_id | ForEach-Object { $_.Group | Sort-Object { ConvertTo-DtJobUtc $_.ts_utc }, seq | Select-Object -Last 1 })
        $running = @($jobs | Where-Object { $_.status -in @('running', 'queued') } | ForEach-Object { "- $($_.job_id): $($_.status); $($_.reason)" }) -join "`n"
        $finished = @($jobs | Where-Object { $_.status -notin @('running', 'queued') } | ForEach-Object { "- $($_.job_id): $($_.status); $($_.reason)" }) -join "`n"
        $runEvents = @($events | Where-Object { $_.job_id -eq 'run' } | ForEach-Object { "- $($_.type): $($_.status); $($_.reason)" }) -join "`n"
        $awaiting = (Get-DtJobApprovals -RunFolder $folder).awaiting
        $pending = if ($null -ne $awaiting) { "$($awaiting.operation): $($awaiting.message)" } else { 'none' }
        $trees = [System.Collections.Generic.List[string]]::new(); $seen = @{}
        foreach ($tree in @(Get-DtJobWorktrees -RunFolder $folder | Where-Object { $_.coordinator_id -ceq $CoordinatorId })) {
            $key = [IO.Path]::GetFullPath([string]$tree.path)
            if ($seen.ContainsKey($key)) { continue }; $seen[$key] = $true
            $branch = if ($tree.branch) { $tree.branch } else { 'detached' }
            $trees.Add("- $($tree.path) [$branch] recorded created $(& $time $tree.ts_utc)")
        }
        if ($null -ne $launched) {
            foreach ($tree in @(Get-DtJobLiveWorktrees -RunFolder $folder -SinceUtc $launched)) {
                $key = [IO.Path]::GetFullPath([string]$tree.path)
                if ($seen.ContainsKey($key)) { continue }; $seen[$key] = $true
                $branch = if ($tree.branch) { $tree.branch } else { 'detached' }
                $trees.Add("- $($tree.path) [$branch] live created $(& $time $tree.created_utc)")
            }
        }
        $worktrees = if ($trees.Count) { $trees -join "`n" } else { 'none' }
        $repeatReads = 'none'
        try {
            $rows = @(foreach ($line in ((Read-DtJobText -Path (Get-DtJobPaths -RunFolder $folder).HookReads) -split '\r?\n')) {
                if (-not $line.Trim()) { continue }
                try {
                    $row = $line | ConvertFrom-Json
                    if ($row.coordinator_id -ceq $CoordinatorId -and $row.path) { $row }
                }
                catch { }
            })
            $top = @($rows | Group-Object -Property path | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, Name | Select-Object -First 5 | ForEach-Object { "- $($_.Count)x $($_.Name)" })
            if ($top.Count) { $repeatReads = $top -join "`n" }
        }
        catch { }
        $checkpoint = [string]$Entry.build_state_path
        $written = if (Test-Path -LiteralPath $checkpoint -PathType Leaf) { & $time (Get-Item -LiteralPath $checkpoint).LastWriteTimeUtc } else { 'unknown' }
        $prefix = @("# Automatic handoff: $CoordinatorId (written by the watcher)", '', "The coordinator was stopped at $Tokens tokens (hard limit $HardLimit) and wrote no handoff of its own, so this was built from the ledger and log; anything it decided but did not record is lost.", '', "Kill time: $(& $time $NowUtc); launch time: $(& $time $launched)", "Latest checkpoint: $(& $clip $checkpoint 400); last write: $written", '', '## Still running', (& $clip $running 600), '', '## Finished in this episode', (& $clip $finished 600), '', '## Run-level events', (& $clip $runEvents 350), '', '## Pending approval', (& $clip $pending 350), '', '## Worktrees', (& $clip $worktrees 500)) -join "`n"
        $prefix = & $clip $prefix 3300
        $prefix += "`n`n## repeat_reads`n$(& $clip $repeatReads 400)"
        $logPath = Join-Path $folder "coordinator-$CoordinatorId.log"
        $activity = if (Test-Path -LiteralPath $logPath) { @((ConvertTo-DtJobReadableText -Text (Read-DtJobText -Path $logPath)) -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -Last 40) -join "`n" } else { '' }
        if ($activity.Length -gt 3000) { $activity = $activity.Substring($activity.Length - 3000) }
        # Longer fences keep log Markdown from closing the block early.
        do {
            $fence = '```'
            foreach ($match in [regex]::Matches($activity, '`{3,}')) { if ($match.Length -ge $fence.Length) { $fence = '`' * ($match.Length + 1) } }
            $content = "$prefix`n`n## Last activity`n$fence`n$activity`n$fence`n`nSuccessor: verify every item above against the job ledger before acting; trust the ledger over this note.`n"
            if ($content.Length -gt 6000) { $activity = $activity.Substring([int][math]::Ceiling($activity.Length / 2)) }
        } while ($content.Length -gt 6000)
        if (-not (Test-Path -LiteralPath $path)) { Write-DtJobAtomic -Path $path -Content $content }
    }
    catch { return }
}

function Invoke-WatcherContextRotation {
    # A managed Codex coordinator past its hard limit is ended here: at once when it has no trusted context
    # hooks, otherwise only as a backstop (see Test-WatcherCoordinatorHooks). Ending it means: kill its process tree, release its lease, and request a continuation so the relaunch rules
    # start a fresh one. Its jobs are detached and keep running. Claude coordinators are left to their
    # hooks, and an irreversible step this coordinator opened defers the kill. A kill that leaves any
    # process running opens a kill-failed episode (kill-failed.json) that holds the run until every
    # survivor is gone. Returns a detail string, or $null when idle.
    param([Parameter(Mandatory)]$Entry, [Parameter(Mandatory)][DateTime]$NowUtc)
    $folder = [string]$Entry.run_folder
    if (Test-Path -LiteralPath (Get-DtJobPaths -RunFolder $folder).KillFailed) { return (Invoke-WatcherKillFailedEpisode -Entry $Entry -NowUtc $NowUtc) }
    $lease = Get-DtJobLease -RunFolder $folder
    if ($null -eq $lease -or $lease.launched_by -ne 'watcher' -or -not $lease.PSObject.Properties['host'] -or $lease.host -ne 'codex') { return $null }
    if ($lease.PSObject.Properties['released_utc'] -and $lease.released_utc) { return $null }
    $pidStart = if ($lease.PSObject.Properties['pid_start_utc']) { $lease.pid_start_utc } else { $null }
    if (-not (Test-DtJobProcessIdentity $lease.pid $pidStart)) { return $null }
    $coordinatorId = [string]$lease.coordinator_id
    $entryBaseline = Get-DtJobContextBaseline -RunFolder $folder -CoordinatorId $coordinatorId
    if ($null -eq $entryBaseline) { return $null }
    try { $tokens = Get-DtCtxTokens -TranscriptHost 'codex' -TranscriptPath ([string]$entryBaseline.transcript_path) }
    catch { return "context unreadable for $coordinatorId" }
    $report = Get-DtCtxState -Tokens $tokens -Baseline ([long]$entryBaseline.baseline_tokens) -TranscriptHost 'codex'
    $pastHardPath = (Get-DtJobPaths -RunFolder $folder).PastHard
    if ($report.state -ne 'rotate') { Remove-Item -LiteralPath $pastHardPath -Force -ErrorAction SilentlyContinue; return $null }
    # A coordinator launched with trusted context hooks is told to hand off at the soft limit and is held
    # to the handoff steps past the hard limit, so it is ended only as a backstop: well past the hard
    # limit, or past it longer than the grace period. Without trusted hooks the hard limit still ends it.
    if (Test-WatcherCoordinatorHooks -RunFolder $folder -CoordinatorId $coordinatorId) {
        $since = $NowUtc
        try {
            $seen = Read-DtJobText -Path $pastHardPath | ConvertFrom-Json -ErrorAction Stop
            if ([string]$seen.coordinator_id -ceq $coordinatorId) { $since = ConvertTo-DtJobUtc $seen.first_seen_utc }
            else { throw 'other coordinator' }
        }
        catch { Write-DtJobAtomic -Path $pastHardPath -Content ([ordered]@{ coordinator_id = $coordinatorId; first_seen_utc = $NowUtc.ToString('o'); tokens = [long]$tokens } | ConvertTo-Json) }
        $overBy = [long]$tokens - [long]$report.hard
        $pastMin = ($NowUtc - $since).TotalMinutes
        $backstop = [math]::Max(5000, [math]::Min($script:WatcherBackstopTokens, $script:WatcherBackstopCeiling - [long]$report.hard))
        if ($overBy -lt $backstop -and $pastMin -lt $script:WatcherBackstopMinutes) {
            return "handoff pending: $coordinatorId at $tokens past hard $($report.hard) for $([math]::Round($pastMin, 1)) min; backstop at +$backstop tokens or $($script:WatcherBackstopMinutes) min"
        }
    }
    $open = @((Split-DtCtxIrreversibleSteps -Open @(Get-DtJobIrreversibleOpen -RunFolder $folder) -Lease $lease).deferring)
    if ($open.Count -gt 0) { return "rotation deferred: $coordinatorId at $tokens past hard $($report.hard), irreversible $($open[0].operation) open" }
    # The coordinator's descendants (the codex process under the wrapper), snapshotted before the kill so
    # each one's exit can be confirmed by pid and start time. A failed snapshot still kills the root tree,
    # but the result cannot be confirmed, so the root is listed as a survivor for the episode check.
    $snapshotError = $null
    $descendants = @()
    try { $descendants = @(Get-WatcherDescendantProcesses -ProcessId ([int]$lease.pid)) }
    catch { $snapshotError = [string]$_.Exception.Message }
    try {
        $knownBefore = @($descendants | ForEach-Object { [int]$_.pid })
        $descendants = @($descendants) + @(Get-WatcherTaggedProcesses -CoordinatorId $coordinatorId | Where-Object { $knownBefore -notcontains [int]$_.pid -and [int]$_.pid -ne [int]$lease.pid })
    }
    catch { }
    $killError = $null
    try { Stop-WatcherProcessTree -ProcessId ([int]$lease.pid) }
    catch { $killError = [string]$_.Exception.Message }
    # A descendant spawned between that snapshot and the kill is not in it, so a second snapshot, walked
    # from the root and each snapshotted descendant even once they have exited, adds any that survived.
    $afterError = $null
    try {
        $after = @(Get-WatcherDescendantProcesses -ProcessId ([int]$lease.pid) -StartUtc $pidStart)
        foreach ($descendant in $descendants) { $after += @(Get-WatcherDescendantProcesses -ProcessId ([int]$descendant.pid) -StartUtc $descendant.start_utc) }
        # Linux re-parents a killed coordinator's children, so neither walk reaches them; their inherited tag does.
        $after += @(Get-WatcherTaggedProcesses -CoordinatorId $coordinatorId)
        $known = @($descendants | ForEach-Object { [int]$_.pid })
        $descendants = @($descendants) + @($after | Where-Object { $known -notcontains [int]$_.pid -and [int]$_.pid -ne [int]$lease.pid } | Group-Object -Property pid | ForEach-Object { $_.Group[0] })
    }
    catch { $afterError = [string]$_.Exception.Message }
    # The lease is released only once the old coordinator and every descendant are provably gone;
    # otherwise the relaunch rules would start a second coordinator beside a survivor.
    $rootRow = [pscustomobject][ordered]@{ pid = [int]$lease.pid; start_utc = $pidStart }
    $liveDescendants = @($descendants | Where-Object { Test-DtJobProcessIdentity $_.pid $_.start_utc } | ForEach-Object { [pscustomobject][ordered]@{ pid = [int]$_.pid; start_utc = $_.start_utc } })
    $survivors = @(@(if ($snapshotError -or $afterError -or (Test-DtJobProcessIdentity $lease.pid $pidStart)) { $rootRow }) + $liveDescendants)
    if ($survivors.Count -gt 0) {
        $why = @(@($killError, $(if ($snapshotError) { "descendant snapshot failed: $snapshotError" }), $(if ($afterError) { "descendant snapshot after the kill failed: $afterError" })) | Where-Object { $_ })
        $episode = [ordered]@{ coordinator_id = $coordinatorId; first_seen_utc = $NowUtc.ToString('o'); survivors = @($survivors); reason = $(if ($why.Count -gt 0) { $why -join '; ' } else { $null }) }
        Write-DtJobAtomic -Path (Get-DtJobPaths -RunFolder $folder).KillFailed -Content ($episode | ConvertTo-Json -Depth 4)
        return (Invoke-WatcherKillFailedEpisode -Entry $Entry -NowUtc $NowUtc -NoRetry)
    }
    Write-WatcherKillHandoff -Entry $Entry -CoordinatorId $coordinatorId -NowUtc $NowUtc -Tokens $tokens -HardLimit $report.hard
    Complete-WatcherRotation -Entry $Entry -CoordinatorId $coordinatorId -NowUtc $NowUtc
    $row = [ordered]@{ coordinator_id = $coordinatorId; tokens_at_kill = [long]$tokens; hard_limit = [long]$report.hard; overshoot = ([long]$tokens - [long]$report.hard); killed_utc = $NowUtc.ToString('o') }
    [System.IO.File]::AppendAllText((Get-DtJobPaths -RunFolder $folder).Rotations, (($row | ConvertTo-Json -Compress) + "`n"), [System.Text.UTF8Encoding]::new($false))
    Remove-Item -LiteralPath $pastHardPath -Force -ErrorAction SilentlyContinue
    return "rotated $coordinatorId at $tokens (hard $($report.hard), overshoot $($row.overshoot))"
}

function Complete-WatcherRotation {
    # Hands the run on: releases the old coordinator's lease (when it still holds it) and requests a continuation.
    # -KillFailedPath ends a kill-failed episode in the same locked block: the file is removed first, so a
    # removal that fails appends nothing, and a completion that finds it already gone does nothing.
    param([Parameter(Mandatory)]$Entry, [Parameter(Mandatory)][string]$CoordinatorId, [Parameter(Mandatory)][DateTime]$NowUtc, [string]$KillFailedPath)
    $folder = [string]$Entry.run_folder
    Invoke-DtJobLocked -RunFolder $folder -Action {
        if ($KillFailedPath) {
            if (-not (Test-Path -LiteralPath $KillFailedPath)) { return }
            Remove-Item -LiteralPath $KillFailedPath -Force -ErrorAction Stop
        }
        $current = Get-DtJobLease -RunFolder $folder
        if ($null -ne $current -and $current.coordinator_id -eq $CoordinatorId) {
            if (-not $current.PSObject.Properties['released_utc']) { $current | Add-Member -NotePropertyName released_utc -NotePropertyValue $null }
            $current.expires_utc = $NowUtc.ToString('o')
            $current.released_utc = $NowUtc.ToString('o')
            Save-DtJobLease -RunFolder $folder -Lease $current
        }
        $state = Get-DtJobRunState -BuildStatePath ([string]$Entry.build_state_path)
        Add-DtJobEvent -RunFolder $folder -JobId 'run' -Type 'continuation_requested' -Status $state.run_status -Reason 'context_rotation' -RequestedBy $CoordinatorId -ConsumedEventSeq $state.last_consumed_event_seq
    }
}

function Invoke-WatcherKillFailedEpisode {
    # One kill-failed episode. On the tick that opens it (-NoRetry) every listed survivor counts, so an
    # unconfirmed kill is never handed on at once. On later ticks, while any listed survivor is alive, its
    # tree kill is retried; Danny is told once per episode. Once every survivor is gone, the run is handed
    # on and the file removed, and the relaunch rules apply as usual.
    param([Parameter(Mandatory)]$Entry, [Parameter(Mandatory)][DateTime]$NowUtc, [switch]$NoRetry)
    $folder = [string]$Entry.run_folder
    $runId = [string]$Entry.run_id
    $path = (Get-DtJobPaths -RunFolder $folder).KillFailed
    $episode = Read-DtJobText -Path $path | ConvertFrom-Json -ErrorAction Stop
    $coordinatorId = [string]$episode.coordinator_id
    $listed = @($episode.survivors)
    $retryErrors = [System.Collections.Generic.List[string]]::new()
    if ($NoRetry) { $live = $listed }
    else {
        $live = @($listed | Where-Object { Test-DtJobProcessIdentity $_.pid $_.start_utc })
        foreach ($survivor in $live) {
            try { Stop-WatcherProcessTree -ProcessId ([int]$survivor.pid) }
            catch { $retryErrors.Add([string]$_.Exception.Message) }
        }
        $live = @($live | Where-Object { Test-DtJobProcessIdentity $_.pid $_.start_utc })
        if ($live.Count -eq 0) {
            # A tagged process the episode did not list (re-parented on Linux) still holds the run.
            $tagged = @(Get-WatcherTaggedProcesses -CoordinatorId $coordinatorId)
            if ($tagged.Count -gt 0) {
                $episode.survivors = @($tagged | ForEach-Object { [pscustomobject][ordered]@{ pid = [int]$_.pid; start_utc = $_.start_utc } })
                Write-DtJobAtomic -Path $path -Content ($episode | ConvertTo-Json -Depth 4)
                $live = @($episode.survivors)
            }
        }
        if ($live.Count -eq 0) {
            Complete-WatcherRotation -Entry $Entry -CoordinatorId $coordinatorId -NowUtc $NowUtc -KillFailedPath $path
            return "rotation kill confirmed: $coordinatorId survivors gone; run handed on"
        }
    }
    $pids = @($live | ForEach-Object { [int]$_.pid }) -join ', '
    $reason = if ($episode.PSObject.Properties['reason'] -and $episode.reason) { " ($($episode.reason))" } else { '' }
    $episodeKey = (ConvertTo-DtJobUtc $episode.first_seen_utc).ToString('yyyyMMddHHmmss')
    $text = "dt-build run $runId could not be handed to a fresh coordinator: its coordinator reached its context limit and the watcher could not stop it$reason. It may still be running as process $pids, and the run stays with it so no second coordinator starts. The watcher retries the kill every tick and hands the run on once it is gone. Stop it with: Stop-Process -Id $pids -Force"
    $alert = Send-DtJobRunAlert -RunFolder $folder -Key "dt-build:${runId}:rotation-kill-failed:${coordinatorId}:$episodeKey" -Message $text
    $retryText = if ($retryErrors.Count -gt 0) { " (retry: $($retryErrors[0]))" } else { '' }
    return "rotation kill failed: $coordinatorId pid $pids still running$reason$retryText; alert $alert"
}

function Get-WatcherDescendantProcesses {
    # Every live descendant of a process, each with its start time for an identity check later. With
    # -StartUtc the walk also runs from a process that has exited, since its children keep its pid as their
    # parent, and returns nothing when the pid now belongs to another process.
    param([Parameter(Mandatory)][int]$ProcessId, $StartUtc)
    $rootStart = Get-DtJobProcessStartUtc -ProcessId $ProcessId
    if ($StartUtc) {
        if ($rootStart -and -not (Test-DtJobProcessIdentity $ProcessId $StartUtc)) { return @() }
        $rootStart = $StartUtc
    }
    if (-not $rootStart) { return @() }
    $all = if ($IsWindows) { @(Get-CimInstance -ClassName Win32_Process -Property ProcessId, ParentProcessId -ErrorAction Stop) }
        else {
            # Linux/Mac: pwsh reads the parent pid from /proc (or ps); same shape as the CIM rows.
            @(Get-Process -ErrorAction Stop | ForEach-Object {
                $parentId = $null; try { $parentId = $_.Parent.Id } catch { }
                if ($null -ne $parentId) { [pscustomobject]@{ ProcessId = $_.Id; ParentProcessId = $parentId } }
            })
        }
    $found = [System.Collections.Generic.List[object]]::new()
    $queue = [System.Collections.Generic.Queue[object]]::new()
    $queue.Enqueue([pscustomobject]@{ pid = $ProcessId; start_utc = $rootStart })
    $seen = [System.Collections.Generic.HashSet[int]]::new()
    [void]$seen.Add($ProcessId)
    while ($queue.Count -gt 0) {
        $node = $queue.Dequeue()
        $parent = [int]$node.pid
        $parentStart = $node.start_utc
        foreach ($child in @($all | Where-Object { [int]$_.ParentProcessId -eq $parent })) {
            $childPid = [int]$child.ProcessId
            if (-not $seen.Add($childPid)) { continue }
            $start = Get-DtJobProcessStartUtc -ProcessId $childPid
            # A child older than its parent belongs to an earlier holder of a reused pid.
            if (-not $start -or ($parentStart -and (ConvertTo-DtJobUtc $start) -lt (ConvertTo-DtJobUtc $parentStart))) { continue }
            $row = [pscustomobject]@{ pid = $childPid; start_utc = $start }
            $found.Add($row)
            $queue.Enqueue($row)
        }
    }
    return @($found)
}

function Stop-WatcherProcessTree {
    # Kills the process and its children and waits briefly for the exit; throws when the kill fails.
    param([Parameter(Mandatory)][int]$ProcessId)
    $process = Get-Process -Id $ProcessId -ErrorAction Stop
    $process.Kill($true)
    [void]$process.WaitForExit(10000)
}

function Send-WatcherStaleIrreversibleAlerts {
    # One DM per stale irreversible step: a step left open by a coordinator that no longer holds the lease
    # defers nothing, so Danny is told once to confirm the step and clear it.
    param([Parameter(Mandatory)]$Entry)
    $folder = [string]$Entry.run_folder
    $runId = [string]$Entry.run_id
    $split = Split-DtCtxIrreversibleSteps -Open @(Get-DtJobIrreversibleOpen -RunFolder $folder) -Lease (Get-DtJobLease -RunFolder $folder)
    $results = [System.Collections.Generic.List[object]]::new()
    foreach ($step in $split.stale) {
        $operation = [string]$step.operation
        $openedUtc = if ($step.PSObject.Properties['began_utc'] -and $step.began_utc) { ConvertTo-DtJobUtc $step.began_utc } else { $null }
        $openedKey = if ($null -ne $openedUtc) { $openedUtc.ToString('o') } else { 'unknown' }
        $openedText = if ($null -ne $openedUtc) { ' opened ' + [System.TimeZoneInfo]::ConvertTimeBySystemTimeZoneId($openedUtc, 'Eastern Standard Time').ToString('yyyy-MM-dd HH:mm') + ' ET' } else { '' }
        $owner = if ($step.PSObject.Properties['coordinator_id'] -and $step.coordinator_id) { "coordinator $($step.coordinator_id)" } else { 'an unnamed coordinator' }
        $text = "dt-build run $runId has an irreversible step `"$operation`"$openedText by $owner, which no longer holds the run. It is still marked open but no longer holds off context limits. Check whether `"$operation`" finished, then clear it with: pwsh -NoProfile -File `"$($script:WatcherDtJob)`" irreversible -RunFolder `"$folder`" -Action end -Operation `"$operation`""
        $alert = Send-DtJobRunAlert -RunFolder $folder -Key "dt-build:${runId}:stale-irreversible:${operation}:$openedKey" -Message $text
        $results.Add([pscustomobject][ordered]@{ operation = $operation; opened_utc = $openedKey; alert = $alert })
    }
    return @($results)
}

function Send-WatcherBootOverdueAlert {
    # One DM when a watcher-launched coordinator is still alive but has not marked bootstrap after its
    # starting window. Inside the window a booting coordinator is not reported as missing or stuck.
    param([Parameter(Mandatory)]$Entry, [Parameter(Mandatory)][DateTime]$NowUtc)
    $folder = [string]$Entry.run_folder
    $lease = Get-DtJobLease -RunFolder $folder
    if ($null -eq $lease -or $lease.launched_by -ne 'watcher' -or ($lease.PSObject.Properties['released_utc'] -and $lease.released_utc)) { return $null }
    if (-not $lease.PSObject.Properties['state'] -or $lease.state -ne 'starting' -or -not $lease.PSObject.Properties['starting_until_utc'] -or -not $lease.starting_until_utc) { return $null }
    if ((Test-DtJobLeaseStarting $lease $NowUtc) -or -not $lease.pid) { return $null }
    $pidStart = if ($lease.PSObject.Properties['pid_start_utc']) { $lease.pid_start_utc } else { $null }
    if (-not (Test-DtJobProcessIdentity $lease.pid $pidStart)) { return $null }
    $runId = [string]$Entry.run_id
    $coordinatorId = [string]$lease.coordinator_id
    $log = Join-Path $folder "coordinator-$coordinatorId.log"
    $text = "dt-build run $runId has a coordinator, $coordinatorId, still running as process $($lease.pid) but has not finished starting (no bootstrap mark) $($script:DtJobLeaseStartingSec / 60) minutes after launch. Its log is $log. The watcher does not start a second coordinator beside it."
    return (Send-DtJobRunAlert -RunFolder $folder -Key "dt-build:${runId}:boot-overdue:$coordinatorId" -Message $text)
}

function Invoke-WatcherRun {
    param([Parameter(Mandatory)]$Entry)
    $folder = [string]$Entry.run_folder
    if (Test-Path -LiteralPath $folder) {
        # A corrupt irreversible.json or context-baseline.json fails only its own step: the run's relaunch,
        # stop, and DM logic still runs, and the error rides on the result.
        $stepErrors = [System.Collections.Generic.List[string]]::new()
        $stale = @()
        $rotation = $null
        try { $stale = @(Send-WatcherStaleIrreversibleAlerts -Entry $Entry) }
        catch { $stepErrors.Add("stale irreversible check failed: $([string]$_.Exception.Message)") }
        try { $rotation = Invoke-WatcherContextRotation -Entry $Entry -NowUtc (Get-WatcherNow) }
        catch {
            # While kill-failed.json exists the rotation step only runs its episode, so the error is that file's.
            $killFailed = (Get-DtJobPaths -RunFolder $folder).KillFailed
            $source = if (Test-Path -LiteralPath $killFailed) { " reading kill-failed.json ($killFailed)" } else { '' }
            $stepErrors.Add("context rotation failed${source}: $([string]$_.Exception.Message)")
        }
        $bootAlert = $null
        try { $bootAlert = Send-WatcherBootOverdueAlert -Entry $Entry -NowUtc (Get-WatcherNow) }
        catch { $stepErrors.Add("boot check failed: $([string]$_.Exception.Message)") }
        $result = Invoke-WatcherRunTick -Entry $Entry -StepErrors $stepErrors
        if ($null -ne $bootAlert) { $result | Add-Member -NotePropertyName boot_overdue -NotePropertyValue $bootAlert -Force }
        if ($null -ne $rotation) { $result | Add-Member -NotePropertyName rotation -NotePropertyValue $rotation -Force }
        if ($stale.Count -gt 0) { $result | Add-Member -NotePropertyName stale_irreversible -NotePropertyValue $stale -Force }
        if ($stepErrors.Count -gt 0) { $result | Add-Member -NotePropertyName step_errors -NotePropertyValue @($stepErrors) -Force }
        $stepAlerts = @(Send-WatcherRepeatedStepErrorAlerts -Entry $Entry -StepErrors @($stepErrors))
        if ($stepAlerts.Count -gt 0) { $result | Add-Member -NotePropertyName step_error_alerts -NotePropertyValue $stepAlerts -Force }
        return $result
    }
    return (Invoke-WatcherRunTick -Entry $Entry)
}

function Send-WatcherRepeatedStepErrorAlerts {
    # The same step error on $script:WatcherStepErrorRepeatTicks consecutive ticks of a run sends one DM,
    # keyed on the run and the error text. step-errors.json holds each error's consecutive count; an error
    # missing from a tick drops out, and a tick with no errors removes the file.
    param([Parameter(Mandatory)]$Entry, [string[]]$StepErrors = @())
    $folder = [string]$Entry.run_folder
    $runId = [string]$Entry.run_id
    $path = (Get-DtJobPaths -RunFolder $folder).StepErrors
    if (@($StepErrors).Count -eq 0) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        return @()
    }
    $prior = @{}
    if (Test-Path -LiteralPath $path) {
        try { foreach ($row in @((Read-DtJobText -Path $path | ConvertFrom-Json -ErrorAction Stop).errors)) { $prior[[string]$row.hash] = [int]$row.count } }
        catch { $prior = @{} }
    }
    $rows = [System.Collections.Generic.List[object]]::new()
    $results = [System.Collections.Generic.List[object]]::new()
    foreach ($errorText in @($StepErrors | Select-Object -Unique)) {
        $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes([string]$errorText))).Substring(0, 12).ToLowerInvariant()
        $count = 1 + $(if ($prior.ContainsKey($hash)) { $prior[$hash] } else { 0 })
        $rows.Add([ordered]@{ hash = $hash; count = $count; text = [string]$errorText })
        if ($count -lt $script:WatcherStepErrorRepeatTicks) { continue }
        # kill-failed.json holds every launch for the run while it exists, so that step's failure is not contained.
        $impact = if ([string]$errorText -match 'kill-failed\.json') { 'Relaunch is held for this run while kill-failed.json exists, so no coordinator starts until the file is fixed or removed.' } else { 'Its relaunch and stop checks still run, but this step does not.' }
        $text = "dt-build run $runId has hit the same watcher error on $count ticks in a row: $errorText. $impact Fix the cause in $folder."
        $alert = Send-DtJobRunAlert -RunFolder $folder -Key "dt-build:${runId}:step-error:$hash" -Message $text
        $results.Add([pscustomobject][ordered]@{ hash = $hash; count = $count; alert = $alert })
    }
    Write-DtJobAtomic -Path $path -Content ([ordered]@{ errors = @($rows) } | ConvertTo-Json -Depth 4)
    return @($results)
}

function Repair-WatcherLostApproval {
    # An approval is recorded in approvals.json and the ledger before the checkpoint's run_status flips to
    # runnable. If something outside dt-job rewrites the checkpoint afterwards (a workspace sync reset did,
    # Oct 14), the run would wait forever on an approval already given. Restore runnable only when the
    # ledger proves it: nothing awaiting, and the newest approval continuation follows the newest await.
    param([Parameter(Mandatory)][string]$RunFolder, [Parameter(Mandatory)][string]$BuildStatePath)
    if ((Get-DtJobRunState -BuildStatePath $BuildStatePath).run_status -ne 'awaiting_danny') { return $null }
    return Invoke-DtJobLocked -RunFolder $RunFolder -Action {
        $state = Get-DtJobRunState -BuildStatePath $BuildStatePath
        if ($state.run_status -ne 'awaiting_danny') { return $null }
        $approvals = Get-DtJobApprovals -RunFolder $RunFolder
        if ($null -ne $approvals.awaiting) { return $null }
        $runEvents = @(Get-DtJobEvents -RunFolder $RunFolder | Where-Object { $_.job_id -eq 'run' })
        $await = @($runEvents | Where-Object { $_.type -eq 'awaiting_danny' } | Select-Object -Last 1)
        $approved = @($runEvents | Where-Object { $_.type -eq 'continuation_requested' -and [string]$_.reason -like 'approved *' } | Select-Object -Last 1)
        if ($approved.Count -eq 0 -or $await.Count -eq 0) { return $null }
        if ([int64]$approved[0].seq -le [int64]$await[0].seq -or [int64]$approved[0].seq -le $state.last_consumed_event_seq) { return $null }
        $operation = ([string]$approved[0].reason).Substring('approved '.Length)
        if (@($approvals.approvals | Where-Object { [string]$_.operation -ceq $operation }).Count -eq 0) { return $null }
        Set-DtJobRunState -BuildStatePath $BuildStatePath -RunStatus 'runnable'
        return "restored run_status runnable from approval of $operation (event $($approved[0].seq)); the checkpoint had been rewritten after the approval"
    }
}

function Invoke-WatcherRunTick {
    param([Parameter(Mandatory)]$Entry, [Collections.Generic.List[string]]$StepErrors = [Collections.Generic.List[string]]::new())
    $folder = [string]$Entry.run_folder
    $runId = [string]$Entry.run_id
    Receive-DtJobQueuedApproval -RunFolder $folder
    if (-not (Test-Path -LiteralPath $folder)) { return [pscustomobject]@{ run_id = $runId; action = 'none'; detail = 'run folder missing' } }
    & pwsh -NoProfile -NonInteractive -File $script:WatcherDtJob reconcile -RunFolder $folder -Json *> $null
    $reconcileExit = $LASTEXITCODE
    # Stalls must reach the director even while a live coordinator is blocked or confused.
    if (Test-Path -LiteralPath ([string]$Entry.build_state_path)) {
        try { Invoke-DtJobStallEscalation -RunFolder $folder -RunId $runId -BuildStatePath ([string]$Entry.build_state_path) }
        catch { $StepErrors.Add("stall escalation failed: $([string]$_.Exception.Message)") }
    }
    # Stop and approval DMs that failed to send are retried while the run still waits on Danny.
    $statePath = [string]$Entry.build_state_path
    $retried = @()
    if (Test-Path -LiteralPath $statePath) {
        $restored = Repair-WatcherLostApproval -RunFolder $folder -BuildStatePath $statePath
        if ($restored) { [IO.File]::AppendAllText((Join-Path $folder 'watcher-repairs.jsonl'), (([ordered]@{ utc = [DateTime]::UtcNow.ToString('o'); repair = $restored } | ConvertTo-Json -Compress) + "`n")) }
    }
    if ((Test-Path -LiteralPath $statePath) -and (Get-DtJobRunState -BuildStatePath $statePath).run_status -eq 'awaiting_danny') {
        $retried = @(Send-DtJobPendingAlerts -RunFolder $folder)
        $escalated = Send-DtJobDelegateEscalation -RunFolder $folder -RunId $runId
        if ($escalated) { $retried += [pscustomobject][ordered]@{ key = 'delegate-escalation'; alert = $escalated } }
    }
    $now = Get-WatcherNow
    $decision = Get-WatcherDecision -Entry $Entry -NowUtc $now
    if ($decision.action -eq 'none') { return [pscustomobject]@{ run_id = $runId; action = 'none'; detail = $decision.detail; reconcile_exit = $reconcileExit; pending_alerts = $retried } }
    if ($decision.action -eq 'notify_interactive') {
        $cursor = (Get-DtJobRunState -BuildStatePath $statePath).last_consumed_event_seq
        $unread = @(Get-DtJobEvents -RunFolder $folder | Where-Object { [long]$_.seq -gt $cursor })
        if ($unread.Count -and @($unread | Where-Object { $_.type -notin @('job_stalled', 'job_stall_acknowledged', 'job_stall_cleared', 'job_stall_escalated') }).Count -eq 0) {
            # A stall uses its timed director boundary, never the generic idle-session DM.
            return [pscustomobject]@{ run_id = $runId; action = 'none'; detail = 'stall awaits coordinator action or its director escalation deadline'; reconcile_exit = $reconcileExit; pending_alerts = $retried }
        }
        # Never replace an interactive coordinator; tell Danny once per waiting period.
        $text = "dt-build run $runId has new results waiting (event $($decision.trigger_seq)) and its interactive session is idle. Reopen that session or run: /dt-build resume $runId"
        $alert = Send-DtJobRunAlert -RunFolder $folder -Key "dt-build:${runId}:interactive:$($decision.trigger_seq)" -Message $text
        return [pscustomobject]@{ run_id = $runId; action = 'notify_interactive'; detail = "alert $alert"; reconcile_exit = $reconcileExit; pending_alerts = $retried }
    }
    $lockPath = (Get-DtJobPaths -RunFolder $folder).CoordinatorLock
    try { $lock = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None) }
    catch [System.IO.IOException] { return [pscustomobject]@{ run_id = $runId; action = 'none'; detail = 'coordinator lock busy'; reconcile_exit = $reconcileExit; pending_alerts = $retried } }
    try {
        $recheck = Get-WatcherDecision -Entry $Entry -NowUtc $now
        $recheckSeq = if ($recheck.PSObject.Properties['trigger_seq']) { $recheck.trigger_seq } else { $null }
        if ($recheck.action -ne $decision.action -or $recheckSeq -ne $decision.trigger_seq) {
            return [pscustomobject]@{ run_id = $runId; action = 'none'; detail = "changed under lock: $($recheck.detail)"; reconcile_exit = $reconcileExit; pending_alerts = $retried }
        }
        $detail = if ($recheck.action -eq 'stop') { Invoke-WatcherStop -Entry $Entry -Decision $recheck -NowUtc $now } else { Invoke-WatcherLaunch -Entry $Entry -Decision $recheck -NowUtc $now }
        $action = if ($detail -like 'changed under run lock*') { 'none' } else { $recheck.action }
        return [pscustomobject]@{ run_id = $runId; action = $action; detail = $detail; reconcile_exit = $reconcileExit; pending_alerts = $retried }
    }
    finally { $lock.Dispose() }
}

function Send-WatcherRegistryAlert {
    # One DM per registry error until the registry parses again. The marker beside the registry holds the
    # error's key; a parse that succeeds deletes it, so a later failure is a new episode with a new key.
    param([Parameter(Mandatory)][string]$ErrorText, [Parameter(Mandatory)][DateTime]$NowUtc)
    $registry = Get-DtJobRegistryPath
    $marker = "$registry.error.json"
    $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($ErrorText))).Substring(0, 12).ToLowerInvariant()
    $current = $null
    if (Test-Path -LiteralPath $marker) { try { $current = Read-DtJobText -Path $marker | ConvertFrom-Json -ErrorAction Stop } catch { $current = $null } }
    if ($null -eq $current -or [string]$current.error_hash -cne $hash) {
        $current = [pscustomobject][ordered]@{ key = "dt-build:registry-error:${hash}:$($NowUtc.ToString('yyyyMMddHHmmssfff'))"; error_hash = $hash; delivered = $false }
    }
    if ([bool]$current.delivered) { return 'already_sent' }
    $text = "dt-build watcher cannot read its run registry $registry, so no run is being watched. Error: $ErrorText. Fix or restore the file; the watcher resumes on the next tick after it parses."
    $sent = $false
    try {
        $raw = & pwsh -NoProfile -NonInteractive -File $script:DtJobAlertScript -Key ([string]$current.key) -Message $text -Json 2>$null
        $sent = [bool]((@($raw) | Where-Object { $_ } | Select-Object -Last 1) | ConvertFrom-Json).sent
    }
    catch { $sent = $false }
    $current.delivered = $sent
    Write-DtJobAtomic -Path $marker -Content ($current | ConvertTo-Json)
    if ($sent) { return 'sent' }
    return 'failed'
}

function Read-WatcherRegistry {
    # A failed registry read (a writer mid-replace, a transient lock) is retried once within the tick
    # before it counts as an error.
    try { return @(Get-DtJobRegistryRuns) }
    catch {
        Start-Sleep -Milliseconds $script:WatcherRegistryRetryMs
        return @(Get-DtJobRegistryRuns)
    }
}

# Dot-sourcing (the tests do) loads the functions only.
if ($MyInvocation.InvocationName -eq '.') { return }

try { $runs = @(Read-WatcherRegistry) }
catch {
    $registryError = [string]$_.Exception.Message
    $alert = Send-WatcherRegistryAlert -ErrorText $registryError -NowUtc (Get-WatcherNow)
    [pscustomobject]@{ run_id = $null; action = 'error'; detail = "registry unreadable: $registryError"; alert = $alert } | ConvertTo-Json -Compress
    exit 2
}
Remove-Item -LiteralPath "$(Get-DtJobRegistryPath).error.json" -Force -ErrorAction SilentlyContinue

$exitCode = 0
foreach ($entry in $runs) {
    try { $result = Invoke-WatcherRun -Entry $entry }
    catch {
        $exitCode = 1
        $result = [pscustomobject]@{ run_id = [string]$entry.run_id; action = 'error'; detail = [string]$_.Exception.Message }
    }
    $result | ConvertTo-Json -Compress
}
exit $exitCode
