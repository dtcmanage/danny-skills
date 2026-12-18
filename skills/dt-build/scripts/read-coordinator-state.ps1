#Requires -Version 7.0
# Compact state navigation, with complete fresh lifecycle and mandatory authorization reads.
# Default output compacts only non-authority navigation (run identity, live jobs/events and
# unresolved digest candidates) and writes the complete full-format text to the private snapshot
# directory. Authority (checkpoint, approvals, operator notes, mandatory originals) is never
# compacted. -Full prints the previous full format.
param(
    [Parameter(Mandatory)][string]$RunFolder,
    [Parameter(Mandatory)][string]$RunId,
    [Parameter(Mandatory)][string]$BuildStatePath,
    [Parameter(Mandatory)][string]$CoordinatorId,
    [ValidateRange(0, 10000)][int]$Part = 0,
    [ValidatePattern('^[a-f0-9]{64}$')][string]$ExpectSha,
    [ValidateSet('current', 'history')][string]$Section = 'current',
    [switch]$Full
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# Capture everything before printing; a failed verification never emits a partial success.
$recordText = & (Join-Path $PSScriptRoot 'read-resume-record.ps1') -RunFolder $RunFolder -RunId $RunId -BuildStatePath $BuildStatePath -CoordinatorId $CoordinatorId
$record = ($recordText -join "`n") | ConvertFrom-Json
$fullRecord = $record | ConvertTo-Json -Depth 20 -Compress
if ($Section -eq 'history') { $recordText; return }
# Codex exec defaults to 10,000 output tokens; a UTF-8 byte ceiling is a
# conservative token upper bound even for non-ASCII authority. Reserve 3,000
# bytes for the header and refreshed evidence; never silently clip that evidence.
$partByteLimit = 6000
$displayByteLimit = 9000
function Split-StateOutput([string]$Text) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    for ($offset = 0; $offset -lt $bytes.Length;) {
        $end = [Math]::Min($offset + $partByteLimit, $bytes.Length)
        while ($end -lt $bytes.Length -and ($bytes[$end] -band 0xC0) -eq 0x80) { $end-- }
        [Text.Encoding]::UTF8.GetString($bytes, $offset, $end - $offset)
        $offset = $end
    }
}
function Get-StateStableCheckpoint([string]$Text) {
    return [regex]::Replace($Text, '(?m)^status_line:[^\r\n]*(?:\r?\n)?', '')
}
function Get-StateHash([string]$Text) {
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
}
function Get-StateHash4Bytes([byte[]]$Bytes) {
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}
# Create: an absent data folder would otherwise resolve to an empty path. Every compact read writes here.
$snapshotDirectory = Join-Path ([Environment]::GetFolderPath('LocalApplicationData', 'Create')) 'dt-build/coordinator-snapshots'
function Initialize-StateSnapshotDirectory {
    if ($IsWindows) { $null = [IO.Directory]::CreateDirectory($snapshotDirectory); return }
    $mode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute
    $null = [IO.Directory]::CreateDirectory($snapshotDirectory, $mode)
    $item = Get-Item -LiteralPath $snapshotDirectory -Force
    if ($item.LinkType -or [IO.File]::GetUnixFileMode($snapshotDirectory) -ne $mode) { throw 'DT_RESUME_SNAPSHOT: snapshot directory must be private (0700) and not a link' }
}
function Get-StateAuthorityRecord($Record) {
    [ordered]@{ approvals = $Record.approvals; operator_notes = $Record.operator_notes; context_wall = $Record.context_wall } | ConvertTo-Json -Depth 20 -Compress
}
function Get-StateLiveData {
    # dt-job explicitly returns before verb dispatch when dot-sourced. Preserve the
    # caller's run folder through its parameter binding; no verb is dispatched.
    . (Join-Path $PSScriptRoot 'dt-job.ps1') -RunFolder $RunFolder
    $live = @(Get-DtJobRecords -RunFolder $RunFolder | Where-Object { $_.status -in @('queued','running','blocked','orphaned') } | Select-Object job_id, status, kind, depends_on, status_reason, working_directory)
    $events = @(Get-DtJobEvents -RunFolder $RunFolder | Select-Object -Last 5)
    return [ordered]@{ jobs = $live; events = $events }
}
function Get-StateLiveEvidence($Data) {
    "## Live jobs and latest five events (evidence only)`n$($Data | ConvertTo-Json -Depth 10 -Compress)"
}
function Get-StateValue($Object, [string]$Name) {
    if ($null -eq $Object -or -not $Object.PSObject.Properties[$Name]) { return $null }
    $value = $Object.$Name
    # ConvertFrom-Json turns ISO timestamps into DateTime; print them back in round-trip form.
    if ($value -is [DateTime]) { return $value.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.FFFFFFFZ', [Globalization.CultureInfo]::InvariantCulture) }
    if ($value -is [DateTimeOffset]) { return $value.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ss.FFFFFFFZ', [Globalization.CultureInfo]::InvariantCulture) }
    return $value
}
function Get-StateClip([AllowNull()]$Value, [int]$Max = 100) {
    if ($null -eq $Value) { return '-' }
    $text = ([string]$Value) -replace '\s*\r?\n\s*', ' / '
    if ($text.Length -gt $Max) { return $text.Substring(0, $Max) + "... ($($text.Length) chars)" }
    return $text
}
function Get-StateLiveEvidenceCompact($Data, [string]$FullPath) {
    # One line per job and per event; the complete JSON is on disk at the printed path.
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add("## Live jobs and latest five events (evidence only; complete JSON: $FullPath)")
    $jobs = @($Data.jobs)
    if (-not $jobs.Count) { $lines.Add('jobs: none queued/running/blocked/orphaned') }
    foreach ($job in $jobs) {
        $depends = @(Get-StateValue $job 'depends_on' | Where-Object { $null -ne $_ })
        $lines.Add("job $(Get-StateValue $job 'job_id') $(Get-StateValue $job 'status') $(Get-StateValue $job 'kind') depends_on=[$($depends -join ',')] reason=$(Get-StateClip (Get-StateValue $job 'status_reason'))")
    }
    foreach ($event in @($Data.events)) {
        $known = @('seq', 'job_id', 'ts_utc', 'type', 'status', 'reason')
        $extra = @($event.PSObject.Properties.Name | Where-Object { $_ -notin $known })
        $line = "event $(Get-StateValue $event 'seq') $(Get-StateValue $event 'ts_utc') $(Get-StateValue $event 'job_id') $(Get-StateValue $event 'type')"
        if ($null -ne (Get-StateValue $event 'status')) { $line += " status=$($event.status)" }
        if ($null -ne (Get-StateValue $event 'reason')) { $line += " reason=$(Get-StateClip $event.reason)" }
        if ($extra.Count) { $line += " (+$($extra -join ','))" }
        $lines.Add($line)
    }
    return $lines -join "`n"
}
function Get-StateIdentityCompact($Record, [string]$RecordPath) {
    # Lifecycle identity in one screen. Authority-bearing fields (approvals, operator notes,
    # context wall, kill handoff, state) stay verbatim JSON; only registration, lease and
    # worktree navigation detail is shortened. The complete record is on disk at the printed path.
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add("## Verified run identity and recovery navigation (compact; complete record JSON: $RecordPath)")
    $handled = @('pin', 'registration', 'lease', 'state', 'approvals', 'operator_notes', 'evidence_notes', 'evidence_notes_label', 'context_wall', 'kill_handoff', 'worktrees')
    $registration = Get-StateValue $Record 'registration'
    if ($null -ne $registration) {
        $lines.Add("run: $(Get-StateValue $registration 'run_id'); managed=$(Get-StateValue $registration 'managed'); pinned_host=$(Get-StateValue $registration 'pinned_host'); director=$(Get-StateClip (Get-StateValue (Get-StateValue $registration 'director') 'name') 80)")
    } else { $lines.Add('run: registration null') }
    $lines.Add("pin: $(ConvertTo-Json -InputObject (Get-StateValue $Record 'pin') -Depth 20 -Compress)")
    $lease = Get-StateValue $Record 'lease'
    if ($null -ne $lease) {
        $lines.Add("lease: $(Get-StateValue $lease 'coordinator_id') host=$(Get-StateValue $lease 'host') launched_by=$(Get-StateValue $lease 'launched_by') state=$(Get-StateValue $lease 'state') expires_utc=$(Get-StateValue $lease 'expires_utc')")
    } else { $lines.Add('lease: null') }
    foreach ($field in @('state', 'approvals', 'operator_notes', 'context_wall', 'kill_handoff')) {
        if ($Record.PSObject.Properties[$field]) { $lines.Add("${field}: $(ConvertTo-Json -InputObject $Record.$field -Depth 20 -Compress)") }
    }
    if ($Record.PSObject.Properties['worktrees'] -and $null -ne $Record.worktrees) {
        foreach ($kind in @($Record.worktrees.PSObject.Properties.Name)) {
            $items = @($Record.worktrees.$kind | Where-Object { $null -ne $_ })
            $lines.Add("worktrees.${kind}: $($items.Count)")
            $paths = @($items | ForEach-Object { if ($_.PSObject.Properties['path']) { [string]$_.path } })
            $parent = if ($paths.Count -gt 1) { Split-Path -Parent $paths[0] } else { '' }
            foreach ($path in $paths) { if ($parent -and -not $path.StartsWith($parent + [IO.Path]::DirectorySeparatorChar)) { $parent = '' } }
            if ($parent) { $lines.Add("  under ${parent}:") }
            foreach ($item in $items) {
                if (-not $item.PSObject.Properties['path']) { $lines.Add("  - $(ConvertTo-Json -InputObject $item -Depth 10 -Compress)"); continue }
                $shown = if ($parent) { $item.path.Substring($parent.Length + 1) } else { $item.path }
                $head = if ($item.PSObject.Properties['head'] -and $item.head) { ([string]$item.head).Substring(0, [Math]::Min(12, ([string]$item.head).Length)) } else { '-' }
                $branch = if ($item.PSObject.Properties['branch'] -and $item.branch) { $item.branch } else { '-' }
                $lines.Add("  - $shown  $branch @ $head")
            }
        }
    }
    foreach ($property in @($Record.PSObject.Properties | Where-Object { $_.Name -notin $handled })) {
        $lines.Add("$($property.Name): $(ConvertTo-Json -InputObject $property.Value -Depth 20 -Compress)")
    }
    return $lines -join "`n"
}
function Write-StatePrivateFile([string]$Path, [string]$Text) {
    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temporary, $Text, [Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $temporary -Destination $Path -Force
}
$identity = "$([IO.Path]::GetFullPath($RunFolder))`n$RunId`n$([IO.Path]::GetFullPath($BuildStatePath))`n$CoordinatorId"
$snapshotPrefix = Get-StateHash $identity
if ($Part -gt 0) {
    # read-resume-record above revalidates the live registration, watcher lease and runnable state on EVERY part.
    Initialize-StateSnapshotDirectory
    if (-not $ExpectSha) { throw 'DT_RESUME_PART: -ExpectSha from the read plan is required' }
    $snapshotPath = Join-Path $snapshotDirectory "$snapshotPrefix-$ExpectSha.json"
    if (-not (Test-Path -LiteralPath $snapshotPath)) { throw 'DT_RESUME_CHANGED: snapshot missing; restart the complete read' }
    $snapshot = [IO.File]::ReadAllText($snapshotPath) | ConvertFrom-Json
    if ((Get-StateHash $snapshot.output) -cne $ExpectSha -or $snapshot.identity -cne $identity) { throw 'DT_RESUME_CHANGED: snapshot integrity mismatch' }
    # Lifecycle jobs and status updates may advance. Authority, cursor and next action may not.
    if ((Get-StateStableCheckpoint ([IO.File]::ReadAllText($BuildStatePath))) -cne $snapshot.checkpoint) { throw 'DT_RESUME_CHANGED: checkpoint changed; restart the complete read' }
    # Rediscover known paths and boundary references, including files absent at part 0.
    $fresh = & (Join-Path $PSScriptRoot 'verify-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath -PreferDigest | ConvertFrom-Json
    if ($fresh.manifest_sha256 -cne $snapshot.manifest_sha256 -or (Get-StateAuthorityRecord $record) -cne $snapshot.authority_record) { throw 'DT_RESUME_CHANGED: authority changed; restart the complete read' }
    $chunks = @(Split-StateOutput $snapshot.output)
    $count = $chunks.Count
    if ($Part -gt $count) { throw "DT_RESUME_PART: requested $Part; only $count parts" }
    $tail = ''
    if ($Part -eq $count) {
        # Fresh evidence is outside the hashed snapshot, explicitly labelled as the final read.
        # Snapshots written before display modes existed carry no mode and were full format.
        $compactSnapshot = $snapshot.PSObject.Properties['mode'] -and $snapshot.mode -eq 'compact'
        $freshData = Get-StateLiveData
        if ($compactSnapshot) {
            $livePath = Join-Path $snapshotDirectory "$snapshotPrefix-$ExpectSha.live-final.json"
            Write-StatePrivateFile $livePath ($freshData | ConvertTo-Json -Depth 10)
            $freshText = Get-StateLiveEvidenceCompact $freshData $livePath
        } else { $freshText = Get-StateLiveEvidence $freshData }
        $tail = "`n`n## Final-part refreshed evidence (supersedes snapshot jobs/events)`n$freshText"
    }
    $recheckText = & (Join-Path $PSScriptRoot 'read-resume-record.ps1') -RunFolder $RunFolder -RunId $RunId -BuildStatePath $BuildStatePath -CoordinatorId $CoordinatorId
    if (((($recheckText -join "`n") | ConvertFrom-Json) | ConvertTo-Json -Depth 20 -Compress) -cne $fullRecord) { throw 'DT_RESUME_CHANGED: run record changed during part collection' }
    # Completion is not deletion: recovery may need every part again. Existing
    # one-day garbage collection bounds retention; all freshness checks still run.
    $display = "State digest part $Part/$count; sha256=$ExpectSha`n" + $chunks[$Part - 1] + "`n"
    if ($tail) { $display += $tail + "`n" }
    if ([Text.Encoding]::UTF8.GetByteCount($display) -gt $displayByteLimit) {
        throw 'DT_RESUME_DISPLAY_BUDGET: refreshed evidence exceeds display budget; do not mark bootstrap'
    }
    [Console]::Out.Write($display)
    return
}
foreach ($required in @('build-state.md', 'build-plan.md')) {
    if (-not (Test-Path -LiteralPath (Join-Path $RunFolder $required) -PathType Leaf)) { throw "DT_RESUME_SOURCE_MISSING: $required" }
}
$checkpoint = [IO.File]::ReadAllText($BuildStatePath)
if (-not (Test-Path -LiteralPath (Join-Path $RunFolder 'authority-digest.json'))) {
    $null = & (Join-Path $PSScriptRoot 'build-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath
}
try {
    $verification = & (Join-Path $PSScriptRoot 'verify-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath -PreferDigest | ConvertFrom-Json
} catch {
    # Upgrade only a fully verified old snapshot. Changed bytes, coverage, pins, checkpoint
    # authority or approvals fail BOTH verifiers and cannot be silently repinned here.
    $legacyOptions = @{ LegacyArtifactKinds = $true }
    try {
        $legacy = & (Join-Path $PSScriptRoot 'verify-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath -PreferDigest @legacyOptions | ConvertFrom-Json
    } catch {
        $legacyOptions = @{ LegacyLifecycleLocators = $true }
        $legacy = & (Join-Path $PSScriptRoot 'verify-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath -PreferDigest @legacyOptions | ConvertFrom-Json
    }
    $oldManifest = [IO.File]::ReadAllText((Join-Path $RunFolder 'authority-digest.json')) | ConvertFrom-Json
    $staging = Join-Path ([IO.Path]::GetTempPath()) ('dt-authority-migration-' + [guid]::NewGuid().ToString('N'))
    try {
        $null = & (Join-Path $PSScriptRoot 'build-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath -DryRun -OutputDirectory $staging
        $candidate = [IO.File]::ReadAllText((Join-Path $staging 'authority-digest.json')) | ConvertFrom-Json
        $oldSources = @($oldManifest.originals | Select-Object path, sha256, bytes, chars, extract) | ConvertTo-Json -Depth 8 -Compress
        $newSources = @($candidate.originals | Select-Object path, sha256, bytes, chars, extract) | ConvertTo-Json -Depth 8 -Compress
        # Lifecycle migration changes checkpoint hashing by removing status_line. The legacy
        # verifier already checked the old checkpoint hash; comparing it to the new algorithm is invalid.
        if ($oldSources -cne $newSources -or ($oldManifest.checkpoint_authority_sha256 -cne $candidate.checkpoint_authority_sha256 -and -not $legacyOptions.ContainsKey('LegacyLifecycleLocators'))) { throw 'DT_RESUME_MIGRATION_CHANGED: sources changed; use full-read fallback' }
        $recheck = & (Join-Path $PSScriptRoot 'verify-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath -PreferDigest @legacyOptions | ConvertFrom-Json
        if ($recheck.manifest_sha256 -cne $legacy.manifest_sha256) { throw 'DT_RESUME_MIGRATION_CHANGED: manifest changed' }
        # Publish the verified, fixed snapshot, pin last. A later source change fails verification.
        foreach ($name in @('authority-digest.md','authority-digest.json','authority-digest.json.sha256')) {
            [IO.File]::WriteAllBytes((Join-Path $RunFolder $name), [IO.File]::ReadAllBytes((Join-Path $staging $name)))
        }
    } finally { if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force } }
    $verification = & (Join-Path $PSScriptRoot 'verify-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath -PreferDigest | ConvertFrom-Json
}
$digest = & (Join-Path $PSScriptRoot 'read-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath -PreferDigest
$blocks = [Collections.Generic.List[string]]::new()
$blocks.Add("# Coordinator state digest`nNavigation is not permission. Mandatory sources below are complete, not summaries.")
$blocks.Add("## Checkpoint (full): $BuildStatePath`n$checkpoint")
# Avoid duplicate text only when a complete original will actually be included below.
foreach ($field in @('approvals', 'operator_notes')) {
    $leaf = if ($field -eq 'approvals') { 'approvals.json' } else { 'operator-notes.json' }
    if ((Join-Path $RunFolder $leaf) -in $verification.mandatory_paths) { $record.PSObject.Properties.Remove($field) }
}
$record.PSObject.Properties.Remove('evidence_notes')
$navigation = 'Complete approvals and standing operator notes appear here or as mandatory originals below. History: rerun with -Section history; event and job evidence: jobs/events.jsonl and jobs/<id>/. Multipart jobs/events are superseded by the final-part refreshed evidence; use that view before marking bootstrap.'
$identityIndex = $blocks.Count
$blocks.Add("## Verified run identity and recovery navigation`n$($record | ConvertTo-Json -Depth 20 -Compress)`n$navigation")
$liveData = Get-StateLiveData
$liveIndex = $blocks.Count
$blocks.Add((Get-StateLiveEvidence $liveData))
# Roadmap implementation is deferred. Preserve the exact Milestones table header and current rows.
$milestones = [regex]::Matches($checkpoint, '(?m)^current_milestone:[^\S\r\n]*([^\r\n]*)$')
$roadmaps = [regex]::Matches($checkpoint, '(?m)^roadmap_path:[^\S\r\n]*([^\r\n]*)$')
if ($milestones.Count -gt 1 -or $roadmaps.Count -gt 1) { throw 'DT_RESUME_MILESTONE: duplicate cursor or roadmap field' }
$milestoneMatch = [regex]::Match($checkpoint, '(?m)^current_milestone:[^\S\r\n]*([^\r\n]*)$')
$roadmapMatch = [regex]::Match($checkpoint, '(?m)^roadmap_path:[^\S\r\n]*([^\r\n]*)$')
if ($milestoneMatch.Success -and -not $roadmapMatch.Success) { throw 'DT_RESUME_MILESTONE: roadmap_path required for current_milestone' }
if ($roadmapMatch.Success -and $milestoneMatch.Success) {
    $roadmapPath = $roadmapMatch.Groups[1].Value.Trim().Trim('`', '"', "'")
    if (-not [IO.Path]::IsPathFullyQualified($roadmapPath)) { $roadmapPath = Join-Path (Split-Path -Parent $BuildStatePath) $roadmapPath }
    $roadmap = [IO.File]::ReadAllText($roadmapPath)
    $tables = [regex]::Matches($roadmap, '(?ims)^## Milestones[^\S\r\n]*\r?\n(.*?)(?=^## |\z)')
    if ($tables.Count -ne 1) { throw 'DT_RESUME_MILESTONE: missing or ambiguous Milestones table' }
    $lines = @($tables[0].Groups[1].Value -split '\r?\n' | Where-Object { $_ -match '^\|' })
    $headers = @($lines | Where-Object { $_ -match '^\|\s*(?i:id)\s*\|' })
    $separators = @($lines | Where-Object { $_ -match '^\|\s*:?-{2,}' })
    if ($headers.Count -ne 1 -or $separators.Count -ne 1) { throw 'DT_RESUME_MILESTONE: missing or ambiguous id column' }
    $data = @($lines | Where-Object { $_ -ne $headers[0] -and $_ -ne $separators[0] })
    $ids = @($data | ForEach-Object { ($_ -split '\|')[1].Trim() })
    if (-not $ids.Count) { throw 'DT_RESUME_MILESTONE: Milestones table has no data rows; add an active id and set current_milestone to that id' }
    if (@($ids | Group-Object -CaseSensitive | Where-Object Count -gt 1).Count) { throw 'DT_RESUME_MILESTONE: duplicate roadmap ids' }
    $current = @($data | Where-Object {
        $id = ($_ -split '\|')[1].Trim()
        $id -and [regex]::IsMatch($milestoneMatch.Groups[1].Value, '(?<![\p{L}\p{N}_.-])' + [regex]::Escape($id) + '(?![\p{L}\p{N}_.-])', [Text.RegularExpressions.RegexOptions]::None)
    })
    if (-not $current.Count) { throw "DT_RESUME_MILESTONE: no roadmap id in current_milestone '$($milestoneMatch.Groups[1].Value)'. Write exactly: current_milestone: $($ids[0]) (or replace $($ids[0]) with an active id from: $($ids -join ', '))." }
    $rows = @($headers[0], $separators[0]) + $current
    $blocks.Add("## Current roadmap rows (navigation only): $roadmapPath`n$($rows -join "`n")")
} else { $blocks.Add('## Current roadmap rows: no current_milestone/roadmap_path declared; use checkpoint next action after marking.') }
$digestIndex = $blocks.Count
$blocks.Add(($digest -join "`n"))
$seen = [Collections.Generic.HashSet[string]]::new($(if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }))
$null = $seen.Add([IO.Path]::GetFullPath($BuildStatePath))
foreach ($path in $verification.mandatory_paths) {
    if (-not $seen.Add([IO.Path]::GetFullPath($path))) { continue }
    $original = & (Join-Path $PSScriptRoot 'read-authority-original.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath -Path $path
    $blocks.Add("## Mandatory original (full): $path`n$($original -join "`n")")
}
# Recheck after collecting sources; no mixture of changed authority may be presented as verified.
$authorityRecheck = & (Join-Path $PSScriptRoot 'verify-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath -PreferDigest | ConvertFrom-Json
if ($authorityRecheck.manifest_sha256 -cne $verification.manifest_sha256) { throw 'DT_RESUME_CHANGED: authority manifest changed during collection' }
$recheckText = & (Join-Path $PSScriptRoot 'read-resume-record.ps1') -RunFolder $RunFolder -RunId $RunId -BuildStatePath $BuildStatePath -CoordinatorId $CoordinatorId
if (((($recheckText -join "`n") | ConvertFrom-Json) | ConvertTo-Json -Depth 20 -Compress) -cne $fullRecord) { throw 'DT_RESUME_CHANGED: run record changed during collection' }
if ((Get-StateStableCheckpoint ([IO.File]::ReadAllText($BuildStatePath))) -cne (Get-StateStableCheckpoint $checkpoint) -or
    ($roadmapMatch.Success -and $milestoneMatch.Success -and [IO.File]::ReadAllText($roadmapPath) -cne $roadmap)) { throw 'DT_RESUME_CHANGED: run record, checkpoint or roadmap changed during collection' }
$output = $blocks -join "`n`n"
if (-not $Full) {
    # Display-time compaction only: the stored run-folder authority files are untouched and
    # every authority block below stays byte-identical to the -Full output. The complete
    # full-format output, record, live evidence and diagnostics are written privately first.
    Initialize-StateSnapshotDirectory
    $fullHash = Get-StateHash $output
    $base = Join-Path $snapshotDirectory "$snapshotPrefix-$fullHash"
    $paths = [ordered]@{ full = "$base.full.md"; record = "$base.record.json"; live = "$base.live.json"; diagnostics = "$base.diagnostics.md" }
    $manifestBytes = [IO.File]::ReadAllBytes((Join-Path $RunFolder 'authority-digest.json'))
    if ((Get-StateHash4Bytes $manifestBytes) -cne $verification.manifest_sha256) { throw 'DT_RESUME_CHANGED: authority manifest changed during collection' }
    $diagnostics = @(([Text.Encoding]::UTF8.GetString($manifestBytes) | ConvertFrom-Json).diagnostics)
    . (Join-Path $PSScriptRoot 'authority-digest.ps1')
    $compact = [Collections.Generic.List[string]]::new($blocks)
    $compact[0] = $blocks[0] + "`nCompact display (rerun with -Full for the full format). Complete full-format output: $($paths.full)"
    $compact[$identityIndex] = (Get-StateIdentityCompact $record $paths.record) + "`n$navigation"
    $compact[$liveIndex] = Get-StateLiveEvidenceCompact $liveData $paths.live
    $compact[$digestIndex] = ConvertTo-AuthorityDigestDisplay -Text $blocks[$digestIndex] -Diagnostics $diagnostics -FullListPointer $paths.diagnostics
    Get-ChildItem -LiteralPath $snapshotDirectory -File |
        Where-Object LastWriteTimeUtc -lt ([DateTime]::UtcNow.AddDays(-1)) | Remove-Item -Force
    Write-StatePrivateFile $paths.full $output
    Write-StatePrivateFile $paths.record (($fullRecord | ConvertFrom-Json) | ConvertTo-Json -Depth 20)
    Write-StatePrivateFile $paths.live ($liveData | ConvertTo-Json -Depth 10)
    Write-StatePrivateFile $paths.diagnostics ($(if ($diagnostics.Count) { (@($diagnostics | ForEach-Object { Get-AuthorityDiagnosticDisplayLine $_ }) -join "`n") + "`n" } else { "- none`n" }))
    $output = $compact -join "`n`n"
}
# Never truncate an authorization source to fit the tool display. Large legacy runs use numbered parts.
$chunks = @(Split-StateOutput $output)
$count = $chunks.Count
$hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($output))).ToLowerInvariant()
if ($ExpectSha -and $ExpectSha -cne $hash) { throw 'DT_RESUME_CHANGED: digest sha256 mismatch; restart the complete read' }
if ($count -gt 1) {
    Initialize-StateSnapshotDirectory
    # Snapshots are temporary bootstrap artifacts, never durable run policy or history.
    Get-ChildItem -LiteralPath $snapshotDirectory -File |
        Where-Object LastWriteTimeUtc -lt ([DateTime]::UtcNow.AddDays(-1)) | Remove-Item -Force
    $snapshot = [ordered]@{ identity = $identity; mode = $(if ($Full) { 'full' } else { 'compact' }); checkpoint = Get-StateStableCheckpoint $checkpoint; manifest_sha256 = $verification.manifest_sha256; authority_record = Get-StateAuthorityRecord ($fullRecord | ConvertFrom-Json); output = $output }
    $snapshotPath = Join-Path $snapshotDirectory "$snapshotPrefix-$hash.json"
    $temporary = "$snapshotPath.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temporary, ($snapshot | ConvertTo-Json -Depth 12 -Compress))
    Move-Item -LiteralPath $temporary -Destination $snapshotPath -Force
    $plan = [ordered]@{ state = 'mandatory_reads_pending'; parts = $count; chars = $output.Length; sha256 = $hash }
    if (-not $Full) { $plan.full_output_path = $paths.full }
    $plan.instruction = 'Run this command with -Part 1 through parts and -ExpectSha <sha256 from this plan>. All parts serve one verified snapshot. Read every part in order, completely and exactly; never summarize or omit text. Use one tool call per part with at least 10000 output tokens. On truncated/missing output or recovery, reread all parts from 1 using this plan (or create a fresh plan if expired). Authority or checkpoint changes require restarting. Do not mark-bootstrap before all parts are read.'
    $plan | ConvertTo-Json -Compress
} else { [Console]::Out.WriteLine($output) }
