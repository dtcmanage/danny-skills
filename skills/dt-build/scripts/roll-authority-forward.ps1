#Requires -Version 7.0
# Roll a run's governing authority forward into ONE current record, so the action-time read set stays
# small by construction (Danny, 2026-10-15: "it really just need to automatically clean up after itself
# and remove anything stale"). Steps, run at a stop/approval transition once the read set passes the soft target (managed-resume.md):
#   prepare  split every stop-record original into clauses and write a ledger with one row per clause
#   (decide) the coordinator marks each clause carry or drop; a drop names its reason and checkable evidence;
#            restatements of one rule may be replaced by one consolidated clause (consolidations.json)
#   compose  build the current record from the carried clauses, verbatim, and the consolidated clauses, plus
#            the provenance sidecar, the rollover boundary and the independent reviewer's prompt
#   (review) one read-only -SingleDispatch reviewer confirms every dropped clause is stale and every
#            consolidated clause keeps every restriction of the clauses it replaces
#   verify   prove nothing live was lost: same sources, every clause decided, carried text verbatim,
#            evidence real, review complete
#   install  re-verify, point the checkpoint's STOP at the rollover, rebuild and verify the digest
# Old stop records stay on disk as evidence; they leave the action-time read set. Lifecycle records
# (operator-notes.json, build-state.md, build-plan.md, the checkpoint) are never rolled.
# -ClosedApprovals archives consumed receipts through the same pipeline; live receipts stay mandatory.
param(
    [Parameter(Mandatory)][ValidateSet('prepare', 'decide', 'compose', 'preview', 'verify', 'install')][string]$Action,
    [Parameter(Mandatory)][string]$RunFolder,
    [Parameter(Mandatory)][string]$BuildStatePath,
    # The rollover folder from prepare; prepare creates RUN/authority-rollover/<utc stamp> when omitted.
    [string]$RolloverDirectory,
    # decide: keyed clause decisions drafted by a worker; defaults to ROLLOVER/decisions.json.
    [string]$DecisionsPath,
    # install: write the checkpoint candidate and report, without replacing the live checkpoint.
    [switch]$CandidateOnly,
    # Explicit lifecycle mode: archive only decided, consumed receipts for accepted milestones.
    [switch]$ClosedApprovals,
    # Opt in to decided, consumed receipts whose milestone is still open; guarded decisions apply.
    [switch]$IncludeConsumedOpenMilestone,
    # Safe operator default for lifecycle recovery: keep every extracted clause verbatim.
    [switch]$CarryAll
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'authority-digest.ps1')
. (Join-Path $PSScriptRoot 'approval-rollover.ps1')

$script:LifecycleNames = @('approvals.json', 'operator-notes.json', 'build-state.md', 'build-plan.md')
# JSON fields that only wire the authority graph together; the rollover replaces the graph itself.
$script:StructuralKeys = @('schema', 'inherited_authority_sources', 'inherited_boundary', 'inherited_boundary_reference', 'source_disposition', 'scope', 'approval_text', 'approval_record', 'operator_notes', 'required_original_records', 'original_inherited_record_count', 'inherited_originals')
$script:DropReasons = @('consumed', 'superseded', 'closed', 'exhausted', 'consolidated')
# v2 records hold clause text only; ids, line ranges and sources live in the provenance sidecar (evidence
# only), so the action-time read set is the live text and nothing else. v1 records (inline markers) still parse.
$script:RecordMarker = '<!-- dt-build authority rollover v2 -->'
$script:RecordMarkerV1 = '<!-- dt-build authority rollover v1 -->'
$script:ProvenanceName = 'current-authority.provenance.json'
# Optional, in the rollover folder: [{text, heading, replaces: [c-ids], why}]. One consolidated clause
# restates several originals; the reviewer must confirm it keeps every restriction of each.
$script:ConsolidationsName = 'consolidations.json'
$script:ConsolidatedHeading = '## Consolidated restatements'
$utf8 = [Text.UTF8Encoding]::new($false)

function Get-Sha([string]$Text) { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($utf8.GetBytes($Text))).ToLowerInvariant() }
function Get-FileSha([string]$Path) { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([IO.File]::ReadAllBytes($Path))).ToLowerInvariant() }
function Get-Normalized([string]$Text) { ($Text -replace '\s+', ' ').Trim() }
function Get-ClauseId([string]$Text) { 'c-' + (Get-Sha (Get-Normalized $Text)).Substring(0, 12) }
function Write-Utf8([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, $utf8) }
function Read-Utf8([string]$Path) { ([IO.File]::ReadAllText($Path, $utf8)).TrimStart([char]0xFEFF) }
function Get-RunRelative([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    $relative = [IO.Path]::GetRelativePath($RunFolder, $full)
    if ($relative.StartsWith('..') -or [IO.Path]::IsPathRooted($relative)) { return $full.Replace('\', '/') }
    return $relative.Replace('\', '/')
}
function Resolve-RunPath([string]$Path) { if ([IO.Path]::IsPathRooted($Path)) { [IO.Path]::GetFullPath($Path) } else { [IO.Path]::GetFullPath((Join-Path $RunFolder $Path)) } }

function Get-RollableSources {
    if ($ClosedApprovals) { return Get-ClosedApprovalSources }
    # The stop-record originals of the current authority graph, from the same discovery the digest uses.
    $null = @(Get-AuthorityInventory -RunFolder $RunFolder -BuildStatePath $BuildStatePath)
    if (-not $script:AuthorityEnumeratedPaths.Count) { throw 'AUTHORITY_ROLLOVER_NO_STOP: the checkpoint names no STOP boundary to roll forward' }
    $checkpoint = [IO.Path]::GetFullPath($BuildStatePath)
    $sources = @($script:AuthorityEnumeratedPaths | Where-Object { $_ -ne $checkpoint -and (Split-Path -Leaf $_) -notin $script:LifecycleNames } | Sort-Object -Unique)
    return [pscustomobject]@{ boundary = $script:AuthorityCurrentBoundary; sources = $sources }
}

function Split-TextClauses([string]$Path, [string]$Text) {
    $clauses = [Collections.Generic.List[object]]::new()
    if ($Text.StartsWith($script:RecordMarker)) {
        # A previous v2 record: the sidecar maps each clause to its exact lines; the id re-proves the text.
        $sidecar = Join-Path (Split-Path -Parent $Path) $script:ProvenanceName
        if (-not (Test-Path -LiteralPath $sidecar)) { throw "AUTHORITY_ROLLOVER_PROVENANCE_MISSING: $sidecar" }
        $provenance = Read-Utf8 $sidecar | ConvertFrom-Json -Depth 32
        $lines = $Text -split "`n"
        foreach ($entry in @($provenance.clauses)) {
            $body = ($lines[([int]$entry.line_start - 1)..([int]$entry.line_end - 1)]) -join "`n"
            if ((Get-ClauseId $body) -ne [string]$entry.id) { throw "AUTHORITY_ROLLOVER_RECORD_MISMATCH: $Path lines $($entry.line_start)-$($entry.line_end) are not clause $($entry.id)" }
            $origins = @($entry.sources | ForEach-Object { [pscustomobject]@{ path = (Resolve-RunPath ([string]$_.path)); locator = [string]$_.locator } })
            $clauses.Add([pscustomobject]@{ text = $body; heading = [string]$entry.heading; origins = $origins })
        }
        return $clauses
    }
    if ($Text.StartsWith($script:RecordMarkerV1)) {
        # A previous rollover record: its clause markers keep each clause's id-stable text and sources.
        foreach ($m in [regex]::Matches($Text, '(?ms)^<!-- clause (c-[0-9a-f]{12}) \| heading: (.*?) \| sources: (.*?) -->\r?\n(.*?)(?=^<!-- clause |\z)')) {
            $body = $m.Groups[4].Value -replace '(\r?\n)+\z', ''
            $origins = @($m.Groups[3].Value -split '; ' | Where-Object { $_ } | ForEach-Object {
                $at = $_.LastIndexOf('#'); [pscustomobject]@{ path = $_.Substring(0, $at); locator = $_.Substring($at + 1) } })
            $clauses.Add([pscustomobject]@{ text = $body; heading = $m.Groups[2].Value; origins = $origins })
        }
        return $clauses
    }
    $lines = $Text -split '\r?\n'
    $heading = ''; $buffer = [Collections.Generic.List[string]]::new(); $start = 0
    $flush = {
        if ($buffer.Count) {
            $clauses.Add([pscustomobject]@{ text = ($buffer -join "`n"); heading = $heading; origins = @([pscustomobject]@{ path = $Path; locator = "L$start-L$($start + $buffer.Count - 1)" }) })
            $buffer.Clear()
        }
    }
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^\s*$') { & $flush; continue }
        if ($line -match '^\s{0,3}#{1,6}\s') { & $flush; $heading = $line.Trim(); continue }
        if ($line -match '^\s*(?:[-*+]|\d+[.)])\s+' -and $buffer.Count) { & $flush }
        if (-not $buffer.Count) { $start = $i + 1 }
        $buffer.Add($line)
    }
    & $flush
    return $clauses
}

function Split-JsonClauses([string]$Path, [string]$Text) {
    $clauses = [Collections.Generic.List[object]]::new()
    $walk = {
        param($Node, [string]$Pointer, [string]$TopKey)
        if ($Node -is [Collections.IDictionary]) {
            foreach ($key in $Node.Keys) { & $walk $Node[$key] "$Pointer/$key" $(if ($TopKey) { $TopKey } else { [string]$key }) }
        }
        elseif ($Node -is [Collections.IList] -and $Node -isnot [string]) {
            for ($i = 0; $i -lt $Node.Count; $i++) { & $walk $Node[$i] "$Pointer/$i" $TopKey }
        }
        elseif ($null -ne $Node) {
            $value = [string]$Node
            $structural = $TopKey -in $script:StructuralKeys
            $clauses.Add([pscustomobject]@{ text = "${Pointer}: $value"; heading = ''; origins = @([pscustomobject]@{ path = $Path; locator = "json:$Pointer" }); structural = $structural })
        }
    }
    $parsed = $Text | ConvertFrom-Json -AsHashtable -Depth 64
    & $walk $parsed '' ''
    # A previous rollover boundary is pure wiring: its live text is the record it points to.
    if ($parsed -is [Collections.IDictionary] -and $parsed['schema'] -eq 'dt-build-authority-rollover/v1') { foreach ($clause in $clauses) { $clause.structural = $true } }
    return $clauses
}

function Get-Clauses([string[]]$Sources) {
    # One row per distinct clause text; identical text in several records keeps every origin.
    $byId = [ordered]@{}
    foreach ($path in $Sources) {
        $text = Read-Utf8 $path
        $parts = if ($ClosedApprovals -and $path -eq (Join-Path $RunFolder 'approvals.json')) { Split-ClosedApprovalClauses $path $text } elseif ([IO.Path]::GetExtension($path) -ieq '.json') { Split-JsonClauses $path $text } else { Split-TextClauses $path $text }
        foreach ($part in $parts) {
            $id = Get-ClauseId $part.text
            $structural = [bool]($part.PSObject.Properties['structural'] -and $part.structural)
            if ($byId.Contains($id)) {
                $row = $byId[$id]
                foreach ($origin in $part.origins) { $row.sources += $origin }
                # An identical ruling can govern several operations. Keep every scope
                # label visible in the mandatory record when its reason is deduplicated.
                if ($ClosedApprovals -and $part.heading -and $part.heading -cne $row.heading) { $row.heading += '; ' + ($part.heading -replace '^##\s+', '') }
                $row.structural = $row.structural -and $structural
                continue
            }
            $byId[$id] = [pscustomobject][ordered]@{ id = $id; text = $part.text; heading = $part.heading; sources = @($part.origins); structural = $structural }
        }
    }
    return @($byId.Values)
}

function Get-Ledger([string]$Directory) {
    $path = Join-Path $Directory 'clauses-ledger.json'
    if (-not (Test-Path -LiteralPath $path)) { throw "AUTHORITY_ROLLOVER_LEDGER_MISSING: $path" }
    return [pscustomobject]@{ path = $path; sha256 = (Get-FileSha $path); data = (Read-Utf8 $path | ConvertFrom-Json -Depth 64) }
}

function Get-Consolidations([string]$Directory) {
    # The optional consolidations file, with each entry's id derived from its text (never trusted from input).
    $path = Join-Path $Directory $script:ConsolidationsName
    if (-not (Test-Path -LiteralPath $path)) { return [pscustomobject]@{ sha256 = $null; items = @() } }
    $items = @(Read-Utf8 $path | ConvertFrom-Json -Depth 16 | ForEach-Object {
        [pscustomobject][ordered]@{ id = (Get-ClauseId ([string]$_.text)); text = [string]$_.text; heading = [string]$_.heading; replaces = @($_.replaces | ForEach-Object { [string]$_ }); why = [string]$_.why }
    })
    return [pscustomobject]@{ sha256 = (Get-FileSha $path); items = $items }
}

function Get-ComposeOutput($Ledger, [string]$LedgerSha, $Consolidations) {
    # The record is clause text only, grouped under each original heading once; consolidated clauses
    # follow under their own heading. The provenance sidecar maps every clause to its record lines.
    $carried = @($Ledger.clauses | Where-Object decision -eq 'carry')
    $drops = @($Ledger.clauses | Where-Object decision -eq 'drop')
    $byId = @{}; foreach ($clause in $Ledger.clauses) { $byId[[string]$clause.id] = $clause }
    $replaced = @($Consolidations.items | ForEach-Object { $_.replaces }).Count
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add($script:RecordMarker)
    $lines.Add('# Current authority (rolled forward)')
    $lines.Add('')
    $lines.Add('Every clause below is carried verbatim from an original stop record, except those under "Consolidated restatements": each of those restates several originals in one and keeps every restriction of each. This record adds no authority of its own; it replaces the original records in the action-time read set. Where each clause came from, and every dropped or consolidated original with its reason and evidence, is in the provenance file and the ledger, which are evidence only.')
    $lines.Add('')
    $lines.Add("- ledger: $(Get-RunRelative $Ledger.ledger_path)")
    $lines.Add("- ledger_sha256: $LedgerSha")
    $lines.Add("- consolidations_sha256: $(if ($Consolidations.sha256) { $Consolidations.sha256 } else { 'none' })")
    $lines.Add("- previous_boundary: $(if ($Ledger.previous_boundary) { Get-RunRelative $Ledger.previous_boundary } else { 'none (closed approvals)' })")
    $lines.Add("- source_records: $(@($Ledger.sources).Count); carried: $($carried.Count); consolidated: $(@($Consolidations.items).Count) replacing $replaced; dropped: $($drops.Count - $replaced)")
    $lines.Add('')
    $entries = [Collections.Generic.List[object]]::new()
    $emit = {
        param([string]$Id, [string]$Kind, [string]$Heading, [string]$Text, $Sources, $Replaces)
        $start = $lines.Count + 1
        foreach ($line in ($Text -split "`n")) { $lines.Add($line) }
        $entry = [ordered]@{ id = $Id; kind = $Kind; heading = $Heading; line_start = $start; line_end = $lines.Count
            sources = @($Sources | ForEach-Object { [ordered]@{ path = (Get-RunRelative ([string]$_.path)); locator = [string]$_.locator } }) }
        if ($Replaces) { $entry.replaces = @($Replaces) }
        $entries.Add($entry)
        $lines.Add('')
    }
    $headings = [Collections.Generic.List[string]]::new()
    foreach ($clause in $carried) { if (-not $headings.Contains([string]$clause.heading)) { $headings.Add([string]$clause.heading) } }
    # Unheaded clauses first, so none reads as part of an unrelated heading's section.
    foreach ($heading in @($headings | Sort-Object { [bool]$_ } -Stable)) {
        if ($heading) { $lines.Add($heading); $lines.Add('') }
        foreach ($clause in @($carried | Where-Object { [string]$_.heading -ceq $heading })) {
            & $emit ([string]$clause.id) 'carry' $heading ([string]$clause.text) $clause.sources $null
        }
    }
    if (@($Consolidations.items).Count) {
        $lines.Add($script:ConsolidatedHeading); $lines.Add('')
        foreach ($item in $Consolidations.items) {
            $sources = @($item.replaces | Where-Object { $byId.ContainsKey($_) } | ForEach-Object { $byId[$_].sources })
            & $emit $item.id 'consolidated' $(if ($item.heading) { $item.heading } else { $script:ConsolidatedHeading }) $item.text $sources $item.replaces
        }
    }
    $provenance = [ordered]@{ schema = 'dt-build-authority-rollover-provenance/v1'; ledger_sha256 = $LedgerSha; consolidations_sha256 = $Consolidations.sha256; record = 'current-authority.md'; clauses = @($entries) }
    return [pscustomobject]@{ record = (($lines -join "`n") + "`n"); provenance = ($provenance | ConvertTo-Json -Depth 12) }
}

function Get-BoundaryText($Ledger, [string]$LedgerSha, [string]$RecordPath) {
    $boundary = [ordered]@{
        schema = 'dt-build-authority-rollover/v1'
        operation = 'authority-rollover'
        note = 'Rolled-forward authority: the record below carries every live clause of the previous graph verbatim. Grants no new authority.'
        inherited_authority_sources = @($RecordPath)
        source_disposition = $RecordPath
        scope = $RecordPath
        approval_text = $RecordPath
        required_original_records = 2
        original_inherited_record_count = 1
        previous_boundary = $Ledger.previous_boundary
        ledger = $Ledger.ledger_path
        ledger_sha256 = $LedgerSha
    }
    return ($boundary | ConvertTo-Json -Depth 5)
}

function Get-ReviewPromptText($Ledger, [string]$LedgerSha, $Consolidations) {
    $dropped = @($Ledger.clauses | Where-Object decision -eq 'drop')
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add('# Independent authority-rollover review')
    $lines.Add('')
    $lines.Add("You are an independent, read-only reviewer. The ledger at $($Ledger.ledger_path) (sha256 $LedgerSha) lists every clause of a dt-build run's governing stop records with a carry or drop decision. Dropped clauses leave the action-time authority the build reads before acting, so a live clause dropped by mistake would silently remove a restriction, pin, gate, allowance or exclusion.")
    $lines.Add('')
    $lines.Add("For each dropped clause below, read its text, its reason and its evidence in the ledger, and check them against the run's records under $RunFolder. Answer stale only when the clause is plainly consumed, superseded, closed or exhausted by that evidence; when in doubt, answer live. Do not edit any file.")
    $lines.Add('')
    $lines.Add("Judge independently: never open, search for or rely on any earlier review of this or any other rollover (review*.json, attempt*-review*, files under authority-rollover/_review-archive). Your evidence is the ledger, the consolidations file and the run's records.")
    if ($ClosedApprovals) {
        $lines.Add('Closed-approval mode: original receipts are preserved byte-for-byte in approvals-original.json; dt-job hydrates archive references. Check closure against acceptance-rows.jsonl, approval_applied events and the checkpoint cursor. An accepted milestone does NOT close standing patterns, holds, caps or pins in its approval reasons. Confirm every live restriction is carried verbatim or covered with strictest values. Unknown fields are clauses too. Carry when in doubt. Return archive_verdict="safe" only if no live authority was lost; otherwise "unsafe".')
        $lines.Add('Prior rolled and archived approval clauses use the same carry/drop/consolidate decisions. Check acceptance for EVERY milestone in the immutable receipt origins, including stacked rollovers. Never drop a clause of a not-yet-accepted milestone unless superseded by a carried clause (or preserved in a covers consolidation). Never discard holds/restrictions: live posting, issuance, mail, source collection, job activation, autoapprove, VM290, 10903/10937 and the November watermark. Protected classes must remain carried or fully preserved in a strictest-wins consolidation. Confirm the superseding clause actually covers the old scope and restrictions. Acceptance proves one-shot work completed, never that standing authority expired. Carry when in doubt.')
    }
    $lines.Add('')
    $items = @($Consolidations.items)
    if ($items.Count) {
        $lines.Add("Some drops have reason consolidated: several restatements replaced by one consolidated clause, listed below with the clauses it replaces. For each consolidated clause, compare it with the full text of every clause it replaces (in the ledger) and answer covers only when it keeps every restriction, pin, gate, allowance limit, exclusion, scope, exception and number of each, with the strictest value winning where they differ; otherwise answer loosens. A clause dropped as consolidated is stale only when its consolidated clause covers it.")
        $lines.Add('')
    }
    $lines.Add('Reply with only this JSON: the first character of your reply is { and the last is }, with no prose, preamble or code fence:')
    $consolidationShape = if ($items.Count) { ", ""consolidations_sha256"": ""$($Consolidations.sha256)"", ""consolidations"": [{""consolidation"": ""<id>"", ""verdict"": ""covers"" or ""loosens"", ""why"": ""<one sentence>""}]" } else { '' }
    $archiveShape = if ($ClosedApprovals) { ', "archive_verdict": "safe" or "unsafe"' } else { '' }
    $lines.Add("{""ledger_sha256"": ""$LedgerSha""$consolidationShape$archiveShape, ""verdicts"": [{""clause"": ""<id>"", ""verdict"": ""stale"" or ""live"", ""why"": ""<one sentence>""}]}")
    $lines.Add('')
    $lines.Add("Dropped clauses ($($dropped.Count)):")
    foreach ($clause in $dropped) { $lines.Add("- $($clause.id) ($($clause.reason))") }
    if ($items.Count) {
        $lines.Add('')
        $lines.Add("Consolidated clauses ($($items.Count)):")
        foreach ($item in $items) {
            $lines.Add('')
            $lines.Add("### $($item.id) replaces $($item.replaces -join ', ')")
            $lines.Add($item.text)
        }
    }
    return ($lines -join "`n") + "`n"
}

function Get-PriorReviewFiles([string]$Directory, [bool]$IncludeCurrent) {
    # Review outputs in the rollover folder other than the current review.json family (and the prompt).
    @(Get-ChildItem -LiteralPath $Directory -File | Where-Object {
        $_.Name -match '(?i)review' -and $_.Name -ne 'review-prompt.md' -and ($IncludeCurrent -or -not $_.Name.StartsWith('review.json'))
    })
}

function Move-PriorReviews([string]$Directory, [bool]$IncludeCurrent) {
    # Archive outside the rollover folder, under RUN/authority-rollover/_review-archive/<rollover>/<utc>/.
    $files = @(Get-PriorReviewFiles $Directory $IncludeCurrent)
    if (-not $files.Count) { return @() }
    $archive = Join-Path (Split-Path -Parent $Directory) ('_review-archive/' + (Split-Path -Leaf $Directory) + '/' + [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss'))
    [IO.Directory]::CreateDirectory($archive) | Out-Null
    foreach ($file in $files) { Move-Item -LiteralPath $file.FullName -Destination (Join-Path $archive $file.Name) }
    return @($files | ForEach-Object { Join-Path $archive $_.Name })
}

function Test-Evidence($Clause, $Ledger, [string]$EventsPath, $Consolidations) {
    $evidence = $Clause.evidence
    if ($null -eq $evidence) { return 'no evidence' }
    $names = @($evidence.PSObject.Properties.Name)
    if ([string]$Clause.reason -eq 'consolidated' -or $names -contains 'consolidation') {
        if ([string]$Clause.reason -ne 'consolidated' -or $names -notcontains 'consolidation') { return 'reason consolidated and evidence {consolidation} go together' }
        $target = @($Consolidations.items | Where-Object id -eq ([string]$evidence.consolidation))
        if ($target.Count -ne 1) { return "consolidation $($evidence.consolidation) is not in $($script:ConsolidationsName)" }
        if ([string]$Clause.id -notin $target[0].replaces) { return "consolidation $($evidence.consolidation) does not list this clause in replaces" }
        return $null
    }
    if ($names -contains 'quote') {
        $quote = [string]$evidence.quote.text
        $path = [string]$evidence.quote.path
        if ((Get-Normalized $quote).Length -lt 12) { return 'quote shorter than 12 characters' }
        $full = if ([IO.Path]::IsPathRooted($path)) { $path } else { Join-Path $RunFolder $path }
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return "quoted file missing: $path" }
        if (-not (Get-Normalized (Read-Utf8 $full)).Contains((Get-Normalized $quote))) { return "quote not found in $path" }
        return $null
    }
    if ($names -contains 'event_seq') {
        if (-not (Test-Path -LiteralPath $EventsPath)) { return 'jobs/events.jsonl missing' }
        $seq = [int]$evidence.event_seq
        $found = Select-String -LiteralPath $EventsPath -Pattern ('"seq":' + $seq + ',') -SimpleMatch -Quiet
        if (-not $found) { return "event seq $seq not in jobs/events.jsonl" }
        return $null
    }
    if ($names -contains 'acceptance_row') {
        $milestone = [string]$evidence.acceptance_row.milestone_id
        $scope = @(Get-ApprovalClauseMilestones $Clause)
        if (-not $ClosedApprovals -or -not $milestone -or $milestone -notin $scope) { return 'acceptance_row must name a milestone in the clause approval origins' }
        if (-not (Test-ApprovalMilestoneAccepted $milestone)) { return "acceptance_row: milestone $milestone is not accepted" }
        return $null
    }
    if ($names -contains 'clause') {
        $target = @($Ledger.clauses | Where-Object id -eq ([string]$evidence.clause))
        if ($target.Count -ne 1) { return "superseding clause $($evidence.clause) is not a carried clause" }
        # A superseding clause later folded into a consolidation still governs through that consolidation.
        if ($target[0].decision -eq 'drop' -and $target[0].reason -eq 'consolidated' -and $target[0].evidence -and $target[0].evidence.PSObject.Properties['consolidation']) {
            $via = @($Consolidations.items | Where-Object { $_.id -eq [string]$target[0].evidence.consolidation -and [string]$target[0].id -in $_.replaces })
            if ($via.Count -eq 1) { return $null }
        }
        if ($target[0].decision -ne 'carry') { return "superseding clause $($evidence.clause) is not a carried clause or a clause consolidated into a carried one" }
        return $null
    }
    return 'evidence must be quote {path,text}, event_seq, acceptance_row {milestone_id}, or clause'
}

function Invoke-Verify([string]$Directory, [switch]$Preview) {
    $errors = [Collections.Generic.List[string]]::new()
    $ledger = Get-Ledger $Directory
    $data = $ledger.data
    $consolidations = Get-Consolidations $Directory
    $current = Get-RollableSources
    # 1. The same authority graph: same boundary, same originals, unchanged since prepare.
    if ([string]$data.previous_boundary -cne [string]$current.boundary) { $errors.Add("STOP boundary changed since prepare: $($current.boundary)") }
    if ($ClosedApprovals) {
        if (($data.approval_closure | ConvertTo-Json -Depth 8 -Compress) -cne ($script:ClosedApprovalState.closure | ConvertTo-Json -Depth 8 -Compress)) { $errors.Add('approval closure evidence or consumed cursor changed since prepare') }
        if ((Get-FileSha (Join-Path $Directory 'approvals-original.json')) -cne (Get-FileSha (Join-Path $RunFolder 'approvals.json'))) { $errors.Add('approval archive snapshot differs from the original') }
    }
    $ledgerPaths = @($data.sources | ForEach-Object { [IO.Path]::GetFullPath([string]$_.path) } | Sort-Object)
    $livePaths = @($current.sources | ForEach-Object { [IO.Path]::GetFullPath($_) } | Sort-Object)
    if (($ledgerPaths -join '|') -ne ($livePaths -join '|')) { $errors.Add('the authority graph has different originals than the ledger') }
    foreach ($source in $data.sources) {
        if (-not (Test-Path -LiteralPath $source.path)) { $errors.Add("source missing: $($source.path)"); continue }
        if ((Get-FileSha $source.path) -ne $source.sha256) { $errors.Add("source changed since prepare: $($source.path)") }
    }
    # 2. Every clause, exactly as extracted, with a valid decision.
    $fresh = @(Get-Clauses $livePaths)
    $freshById = @{}; foreach ($row in $fresh) { $freshById[$row.id] = $row }
    $ledgerIds = @($data.clauses | ForEach-Object id)
    if ((@($fresh.id | Sort-Object) -join '|') -ne (@($ledgerIds | Sort-Object) -join '|')) { $errors.Add('ledger clauses differ from a fresh extraction of the sources') }
    $eventsPath = Join-Path $RunFolder 'jobs/events.jsonl'
    foreach ($clause in $data.clauses) {
        $row = $freshById[[string]$clause.id]
        if ($ClosedApprovals -and $row) {
            foreach ($problem in @(Test-ApprovalClauseDecision $row $clause $data $consolidations)) { $errors.Add("$($clause.id): $problem") }
        }
        if ($row -and $row.text -cne [string]$clause.text) { $errors.Add("$($clause.id): ledger text differs from the source") }
        if ($row -and (($row.sources | ConvertTo-Json -Depth 8 -Compress) -cne ($clause.sources | ConvertTo-Json -Depth 8 -Compress) -or $row.heading -cne $clause.heading)) { $errors.Add("$($clause.id): ledger origins or heading differs from the source") }
        switch ([string]$clause.decision) {
            'carry' { }
            'structural' { if (-not ($row -and $row.structural)) { $errors.Add("$($clause.id): only graph-wiring JSON fields may be structural") } }
            'drop' {
                if ([string]$clause.reason -notin $script:DropReasons) { $errors.Add("$($clause.id): drop reason must be one of $($script:DropReasons -join ', ')") }
                $problem = Test-Evidence $clause $data $eventsPath $consolidations
                if ($problem) { $errors.Add("$($clause.id): $problem") }
            }
            default { $errors.Add("$($clause.id): no decision (carry or drop)") }
        }
    }
    # 2b. Each consolidated clause replaces at least two dropped clauses, each exactly once, and is new text.
    $decisionById = @{}; foreach ($clause in $data.clauses) { $decisionById[[string]$clause.id] = $clause }
    $claimed = @{}
    foreach ($item in $consolidations.items) {
        if (-not $item.text.Trim()) { $errors.Add('a consolidated clause has no text') }
        if (@($consolidations.items | Where-Object id -eq $item.id).Count -gt 1) { $errors.Add("$($item.id): consolidated text appears twice") }
        if ($decisionById.ContainsKey($item.id)) { $errors.Add("$($item.id): consolidated text is identical to a ledger clause; carry that clause instead") }
        if (@($item.replaces | Sort-Object -Unique).Count -lt 2) { $errors.Add("$($item.id): a consolidated clause must replace at least two clauses") }
        foreach ($id in $item.replaces) {
            if ($claimed.ContainsKey($id)) { $errors.Add("$id is replaced by two consolidated clauses") }
            $claimed[$id] = $true
            $row = $decisionById[$id]
            if (-not $row -or $row.decision -ne 'drop' -or $row.reason -ne 'consolidated' -or [string]$row.evidence.consolidation -ne $item.id) { $errors.Add("$($item.id): replaced clause $id must be a drop with reason consolidated naming this consolidation") }
        }
    }
    # 3. The record, sidecar, boundary and review prompt are exactly what compose produces from this ledger.
    $recordPath = Join-Path $Directory 'current-authority.md'
    $provenancePathOut = Join-Path $Directory $script:ProvenanceName
    $boundaryPath = Join-Path $Directory 'next-operation-boundary.json'
    $promptPath = Join-Path $Directory 'review-prompt.md'
    $composed = Get-ComposeOutput $data $ledger.sha256 $consolidations
    foreach ($pair in @(@($recordPath, $composed.record), @($provenancePathOut, $composed.provenance), @($boundaryPath, (Get-BoundaryText $data $ledger.sha256 $recordPath)), @($promptPath, (Get-ReviewPromptText $data $ledger.sha256 $consolidations)))) {
        if (-not (Test-Path -LiteralPath $pair[0])) { $errors.Add("compose output missing: $($pair[0])"); continue }
        if ((Read-Utf8 $pair[0]) -cne $pair[1]) { $errors.Add("$(Split-Path -Leaf $pair[0]) differs from compose output for this ledger") }
    }
    # 4. One independent read-only single-dispatch review confirms every drop.
    foreach ($stray in @(Get-PriorReviewFiles $Directory $false)) { $errors.Add("an earlier review sits in the rollover folder ($($stray.Name)); compose again to archive it, then review again") }
    $dropIds = @($data.clauses | Where-Object decision -eq 'drop' | ForEach-Object id)
    $reviewPath = Join-Path $Directory 'review.json'
    $provenancePath = "$reviewPath.provenance.json"
    if (($dropIds.Count -or $ClosedApprovals) -and -not $Preview) {
        if (-not (Test-Path -LiteralPath $reviewPath) -or -not (Test-Path -LiteralPath $provenancePath)) { $errors.Add('independent review missing: run one reviewer with -SingleDispatch -ReadOnly -AdHoc -PromptPath review-prompt.md -OutputPath review.json') }
        else {
            $provenance = Read-Utf8 $provenancePath | ConvertFrom-Json
            if (-not $provenance.pass) { $errors.Add('review dispatch did not pass') }
            if (-not ($provenance.PSObject.Properties['single_dispatch'] -and $provenance.single_dispatch)) { $errors.Add('review was not dispatched with -SingleDispatch') }
            if ($provenance.output_sha256 -ne (Get-FileSha $reviewPath)) { $errors.Add('review.json differs from the reviewer output its provenance records') }
            if ((Test-Path -LiteralPath $promptPath) -and $provenance.prompt_sha256 -ne (Get-FileSha $promptPath)) { $errors.Add('review used a different prompt than review-prompt.md') }
            $reviewText = (Read-Utf8 $reviewPath).Trim() -replace '^```(?:json)?\s*', '' -replace '\s*```$', ''
            try { $review = $reviewText | ConvertFrom-Json -Depth 16 } catch { $review = $null; $errors.Add('review.json is not JSON') }
            if ($review) {
                if ($ClosedApprovals -and (-not $review.PSObject.Properties['archive_verdict'] -or $review.archive_verdict -cne 'safe')) { $errors.Add('reviewer did not confirm safe closed-approval archival') }
                if ($review.ledger_sha256 -ne $ledger.sha256) { $errors.Add('review names a different ledger') }
                $verdicts = @{}; foreach ($v in @($review.verdicts)) { $verdicts[[string]$v.clause] = [string]$v.verdict }
                foreach ($id in $dropIds) {
                    if (-not $verdicts.ContainsKey($id)) { $errors.Add("review has no verdict for dropped clause $id") }
                    elseif ($verdicts[$id] -ne 'stale') { $errors.Add("reviewer says dropped clause $id is $($verdicts[$id])") }
                }
                if (@($consolidations.items).Count) {
                    if (-not $review.PSObject.Properties['consolidations_sha256'] -or $review.consolidations_sha256 -ne $consolidations.sha256) { $errors.Add('review names different consolidations') }
                    $covers = @{}; foreach ($v in @($review.consolidations)) { $covers[[string]$v.consolidation] = [string]$v.verdict }
                    foreach ($item in $consolidations.items) {
                        if (-not $covers.ContainsKey($item.id)) { $errors.Add("review has no verdict for consolidated clause $($item.id)") }
                        elseif ($covers[$item.id] -ne 'covers') { $errors.Add("reviewer says consolidated clause $($item.id) $($covers[$item.id])") }
                    }
                }
            }
        }
    }
    $recordChars = if (Test-Path -LiteralPath $recordPath) { (Read-Utf8 $recordPath).Length } else { 0 }
    if ($recordChars -gt $script:AuthorityReadCeilingChars) { $errors.Add("the record is $recordChars chars, over the $($script:AuthorityReadCeilingChars)-char read ceiling: drop or consolidate more before review") }
    return [pscustomobject][ordered]@{
        pass = ($errors.Count -eq 0)
        errors = @($errors)
        rollover_directory = $Directory
        ledger_sha256 = $ledger.sha256
        source_records = @($data.sources).Count
        source_chars = [long](@($data.sources | ForEach-Object { [long]$_.chars }) | Measure-Object -Sum).Sum
        clauses = @($data.clauses).Count
        carried = @($data.clauses | Where-Object decision -eq 'carry').Count
        dropped = $dropIds.Count
        consolidated = @($consolidations.items).Count
        record_chars = $recordChars
        ceiling_chars = $script:AuthorityReadCeilingChars
    }
}

$RunFolder = [IO.Path]::GetFullPath($RunFolder)
$BuildStatePath = [IO.Path]::GetFullPath($BuildStatePath)
if ($RolloverDirectory) { $RolloverDirectory = [IO.Path]::GetFullPath($RolloverDirectory) }
if ($Action -ne 'prepare' -and $RolloverDirectory) {
    $modeLedger = (Get-Ledger $RolloverDirectory).data
    $ClosedApprovals = [bool]($modeLedger.PSObject.Properties['approval_closure'])
    $IncludeConsumedOpenMilestone = [bool]($ClosedApprovals -and $modeLedger.approval_closure.PSObject.Properties['include_consumed_open_milestone'] -and $modeLedger.approval_closure.include_consumed_open_milestone)
}
if ($IncludeConsumedOpenMilestone -and -not $ClosedApprovals) { throw 'AUTHORITY_APPROVAL_MODE: -IncludeConsumedOpenMilestone requires -ClosedApprovals' }
switch ($Action) {
    'prepare' {
        $current = Get-RollableSources
        if (-not $RolloverDirectory) { $RolloverDirectory = Join-Path $RunFolder ('authority-rollover/' + [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss')) }
        $RolloverDirectory = [IO.Path]::GetFullPath($RolloverDirectory)
        if ($ClosedApprovals -and ([IO.Path]::GetRelativePath($RunFolder, $RolloverDirectory)).StartsWith('..')) { throw 'AUTHORITY_APPROVAL_DIRECTORY: rollover must be inside the run' }
        if (Test-Path -LiteralPath (Join-Path $RolloverDirectory 'clauses-ledger.json')) { throw "AUTHORITY_ROLLOVER_EXISTS: $RolloverDirectory already has a ledger" }
        [IO.Directory]::CreateDirectory($RolloverDirectory) | Out-Null
        $clauses = @(Get-Clauses $current.sources | ForEach-Object {
            [pscustomobject][ordered]@{ id = $_.id; text = $_.text; heading = $_.heading; sources = @($_.sources); decision = $(if ($_.structural) { 'structural' } elseif ($CarryAll -or ($ClosedApprovals -and ($script:ClosedApprovalState.document.PSObject.Properties['authority_rollover'] -or $IncludeConsumedOpenMilestone))) { 'carry' } else { $null }); reason = $null; evidence = $null }
        })
        $ledgerPath = Join-Path $RolloverDirectory 'clauses-ledger.json'
        $ledger = [ordered]@{
            schema = 'dt-build-authority-rollover-ledger/v1'
            run_folder = $RunFolder
            checkpoint = $BuildStatePath
            prepared_at_utc = [datetime]::UtcNow.ToString('o')
            ledger_path = $ledgerPath
            previous_boundary = $current.boundary
            decision_rules = "Use -Action decide -DecisionsPath decisions.json to apply keyed clause decisions, or decide null clauses in this ledger. A drop needs reason ($($script:DropReasons -join '|')) and evidence: {quote:{path,text}}, {event_seq:N}, {acceptance_row:{milestone_id:'M01'}} for an accepted approval milestone, or {clause:'c-...'} naming its carried superseding clause. Open-milestone clauses require carried supersession or a covering consolidation; protected holds cannot be discarded. Consolidations in $($script:ConsolidationsName) ([{text, heading, replaces:[c-ids], why}]) preserve every restriction with strictest values; mark replacements drop, reason consolidated, evidence {consolidation:'<id>'}. Every drop needs an independent stale verdict; every consolidation needs covers. Carry when in doubt. Never edit id, text, heading or sources."
            sources = @($current.sources | ForEach-Object { [ordered]@{ path = $_; sha256 = (Get-FileSha $_); chars = (Read-Utf8 $_).Length } })
            clauses = $clauses
        }
        if ($ClosedApprovals) {
            $ledger.approval_closure = $script:ClosedApprovalState.closure
            $snapshot = [IO.File]::Open((Join-Path $RolloverDirectory 'approvals-original.json'), 'CreateNew', 'Write', 'None')
            try { $bytes = [IO.File]::ReadAllBytes((Join-Path $RunFolder 'approvals.json')); $snapshot.Write($bytes, 0, $bytes.Length) } finally { $snapshot.Dispose() }
        }
        Write-Utf8 $ledgerPath ($ledger | ConvertTo-Json -Depth 32)
        [ordered]@{ status = 'prepared'; rollover_directory = $RolloverDirectory; ledger = $ledgerPath; source_records = $current.sources.Count; clauses = $clauses.Count; to_decide = @($clauses | Where-Object { $null -eq $_.decision }).Count; next = 'decide every null clause in the ledger, then -Action compose' } | ConvertTo-Json -Compress
    }
    'decide' {
        if (-not $RolloverDirectory) { throw 'AUTHORITY_ROLLOVER_DIRECTORY: pass -RolloverDirectory from prepare' }
        if (-not $DecisionsPath) { $DecisionsPath = Join-Path $RolloverDirectory 'decisions.json' }
        $decisions = Read-Utf8 $DecisionsPath | ConvertFrom-Json -AsHashtable -Depth 32
        if ($decisions -isnot [Collections.IDictionary]) { throw 'AUTHORITY_ROLLOVER_DECISIONS: expected clause-id keyed object' }
        $ledger = Get-Ledger $RolloverDirectory
        $byId = @{}; foreach ($clause in $ledger.data.clauses) { $byId[[string]$clause.id] = $clause }
        $consolidations = Get-Consolidations $RolloverDirectory
        foreach ($id in $decisions.Keys) {
            if (-not $byId.ContainsKey($id)) { throw "AUTHORITY_ROLLOVER_DECISIONS: unknown clause $id" }
            $inputDecision = $decisions[$id]
            $choice = if ($inputDecision -is [string]) { $inputDecision } else { [string]$inputDecision['decision'] }
            $clause = $byId[$id]
            if ($clause.decision -eq 'structural') { throw "AUTHORITY_ROLLOVER_DECISIONS: structural clause $id cannot be decided" }
            $clause.reason = $null; $clause.evidence = $null
            switch -CaseSensitive ($choice) {
                'carry' { $clause.decision = 'carry' }
                'drop' {
                    $clause.decision = 'drop'; $clause.reason = [string]$inputDecision['reason']
                    $clause.evidence = $inputDecision['evidence'] | ConvertTo-Json -Depth 16 | ConvertFrom-Json -Depth 16
                }
                'consolidated' {
                    $clause.decision = 'drop'; $clause.reason = 'consolidated'
                    $targetId = if ($inputDecision -is [string]) { '' } else { [string]$inputDecision['consolidation'] }
                    if (-not $targetId) {
                        $targets = @($consolidations.items | Where-Object { $id -cin $_.replaces })
                        if ($targets.Count -ne 1) { throw "AUTHORITY_ROLLOVER_DECISIONS: $id needs exactly one consolidation listing it in replaces" }
                        $targetId = $targets[0].id
                    }
                    $clause.evidence = [pscustomobject]@{ consolidation = $targetId }
                }
                default { throw "AUTHORITY_ROLLOVER_DECISIONS: $id must be carry, drop or consolidated" }
            }
        }
        $current = Get-RollableSources
        $fresh = @{}; foreach ($row in @(Get-Clauses $current.sources)) { $fresh[$row.id] = $row }
        foreach ($clause in $ledger.data.clauses) {
            if ($ClosedApprovals -and $fresh.ContainsKey($clause.id)) {
                $problems = @(Test-ApprovalClauseDecision $fresh[$clause.id] $clause $ledger.data $consolidations)
                if ($problems.Count) { throw "AUTHORITY_ROLLOVER_DECISIONS: $($clause.id): $($problems -join '; ')" }
            }
            if ($clause.decision -eq 'drop') {
                if ($clause.reason -notin $script:DropReasons) { throw "AUTHORITY_ROLLOVER_DECISIONS: invalid drop reason for $($clause.id)" }
                $problem = Test-Evidence $clause $ledger.data (Join-Path $RunFolder 'jobs/events.jsonl') $consolidations
                if ($problem) { throw "AUTHORITY_ROLLOVER_DECISIONS: $($clause.id): $problem" }
            }
        }
        # Validate the whole batch before replacing the ledger; compose invalidates stale reviews.
        $temp = "$($ledger.path).$([guid]::NewGuid().ToString('N')).tmp"
        try { Write-Utf8 $temp ($ledger.data | ConvertTo-Json -Depth 64); [IO.File]::Move($temp, $ledger.path, $true) }
        finally { if (Test-Path -LiteralPath $temp) { [IO.File]::Delete($temp) } }
        [ordered]@{ status = 'decided'; decisions = $decisions.Count; ledger = $ledger.path; next = '-Action compose, preview, independent review, verify and install' } | ConvertTo-Json -Compress
    }
    'compose' {
        if (-not $RolloverDirectory) { throw 'AUTHORITY_ROLLOVER_DIRECTORY: pass -RolloverDirectory from prepare' }
        $ledger = Get-Ledger $RolloverDirectory
        $undecided = @($ledger.data.clauses | Where-Object { [string]$_.decision -notin @('carry', 'drop', 'structural') })
        if ($undecided.Count) { throw "AUTHORITY_ROLLOVER_UNDECIDED: $($undecided.Count) clause(s) have no carry/drop decision, first $($undecided[0].id)" }
        $RolloverDirectory = [IO.Path]::GetFullPath($RolloverDirectory)
        $consolidations = Get-Consolidations $RolloverDirectory
        if ($ClosedApprovals) {
            $current = Get-RollableSources
            $fresh = @{}; foreach ($row in @(Get-Clauses $current.sources)) { $fresh[$row.id] = $row }
            foreach ($clause in $ledger.data.clauses) {
                if (-not $fresh.ContainsKey($clause.id)) { continue }
                $problems = @(Test-ApprovalClauseDecision $fresh[$clause.id] $clause $ledger.data $consolidations)
                if ($problems.Count) { throw "$($clause.id): $($problems -join '; ')" }
            }
        }
        $recordPath = Join-Path $RolloverDirectory 'current-authority.md'
        $composed = Get-ComposeOutput $ledger.data $ledger.sha256 $consolidations
        Write-Utf8 $recordPath $composed.record
        Write-Utf8 (Join-Path $RolloverDirectory $script:ProvenanceName) $composed.provenance
        Write-Utf8 (Join-Path $RolloverDirectory 'next-operation-boundary.json') (Get-BoundaryText $ledger.data $ledger.sha256 $recordPath)
        $promptPath = Join-Path $RolloverDirectory 'review-prompt.md'
        $promptText = Get-ReviewPromptText $ledger.data $ledger.sha256 $consolidations
        # A review answers one prompt: when the prompt changes, the old review leaves the folder, and an
        # earlier review left beside the outputs always does, so the next reviewer cannot anchor on it.
        $promptChanged = -not (Test-Path -LiteralPath $promptPath) -or (Read-Utf8 $promptPath) -cne $promptText
        $archived = @(Move-PriorReviews $RolloverDirectory $promptChanged)
        Write-Utf8 $promptPath $promptText
        [ordered]@{ status = 'composed'; archived_reviews = $archived; record = $recordPath; record_chars = $composed.record.Length; ceiling_chars = $script:AuthorityReadCeilingChars; within_ceiling = ($composed.record.Length -le $script:AuthorityReadCeilingChars); dropped = @($ledger.data.clauses | Where-Object decision -eq 'drop').Count; consolidated = @($consolidations.items).Count; next = 'dispatch one reviewer: invoke-codex-chunk.ps1 (or invoke-claude-chunk.ps1) -ReadOnly -AdHoc -SingleDispatch -PromptPath review-prompt.md -OutputPath review.json, then -Action verify' } | ConvertTo-Json -Compress
    }
    'verify' {
        if (-not $RolloverDirectory) { throw 'AUTHORITY_ROLLOVER_DIRECTORY: pass -RolloverDirectory from prepare' }
        $result = Invoke-Verify ([IO.Path]::GetFullPath($RolloverDirectory))
        $result | ConvertTo-Json -Depth 6 -Compress
        if (-not $result.pass) { exit 1 }
    }
    'preview' {
        if (-not $RolloverDirectory -or -not $ClosedApprovals) { throw 'AUTHORITY_APPROVAL_PREVIEW: preview requires a prepared -ClosedApprovals ledger' }
        $result = Invoke-Verify $RolloverDirectory -Preview
        if (-not $result.pass) { $result | ConvertTo-Json -Depth 8 -Compress; exit 1 }
        $report = Get-ApprovalPreview $RolloverDirectory
        $report.review_required = $true
        $report.installable = $false
        $report | ConvertTo-Json -Depth 16 -Compress
        if (-not $report.within_ceiling) { exit 1 }
    }
    'install' {
        if (-not $RolloverDirectory) { throw 'AUTHORITY_ROLLOVER_DIRECTORY: pass -RolloverDirectory from prepare' }
        $RolloverDirectory = [IO.Path]::GetFullPath($RolloverDirectory)
        $result = Invoke-Verify $RolloverDirectory
        if (-not $result.pass) { $result | ConvertTo-Json -Depth 6 -Compress; exit 1 }
        if ($ClosedApprovals) {
            if ($CandidateOnly) { Get-ApprovalPreview $RolloverDirectory | ConvertTo-Json -Depth 16 -Compress }
            else { Install-ClosedApprovals $RolloverDirectory }
            break
        }
        $checkpointText = Read-Utf8 $BuildStatePath
        $stopLine = [regex]::Match($checkpointText, '(?m)^(\s*(?:-\s*)?)STOP=.*$')
        if (-not $stopLine.Success) { throw 'AUTHORITY_ROLLOVER_NO_STOP: the checkpoint has no STOP= line to repoint' }
        $candidate = $checkpointText.Substring(0, $stopLine.Index) + $stopLine.Groups[1].Value + 'STOP=' + $RolloverDirectory.Replace('\', '/') + $checkpointText.Substring($stopLine.Index + $stopLine.Length)
        # The checkpoint writer requires a status_line; a checkpoint written before it existed gets a plain one here.
        if ($candidate -notmatch '(?m)^status_line:') {
            $statusLine = 'status_line: Authority was rolled forward into one current record; the next step in this checkpoint is unchanged.'
            $cursorLine = [regex]::Match($candidate, '(?m)^last_consumed_event_seq:[^\r\n]*\r?\n')
            $candidate = if ($cursorLine.Success) { $candidate.Insert($cursorLine.Index + $cursorLine.Length, "$statusLine`n") } else { "$statusLine`n$candidate" }
        }
        $candidatePath = Join-Path $RolloverDirectory 'checkpoint-candidate.md'
        Write-Utf8 $candidatePath $candidate
        # What the action-time read set becomes, and any pre-rollover original the checkpoint still requires.
        try {
            $null = @(Get-AuthorityInventory -RunFolder $RunFolder -BuildStatePath $candidatePath)
            $after = @(Get-AuthorityInventory -RunFolder $RunFolder -BuildStatePath $candidatePath)
        }
        catch {
            # A checkpoint line that names stop-folder files (STOP/next-scope.md and the like) resolves into
            # the rollover once STOP moves, where only the record and its boundary exist. Name those lines.
            $missing = @([string]$_.Exception.Message -replace '^AUTHORITY_MISSING:\s*', '' -split ';\s*' | Where-Object { $_ -and [IO.Path]::GetFullPath($_).StartsWith($RolloverDirectory, [StringComparison]::OrdinalIgnoreCase) })
            if (-not ([string]$_.Exception.Message).StartsWith('AUTHORITY_MISSING') -or -not $missing.Count) { throw }
            $leaves = @($missing | ForEach-Object { Split-Path -Leaf $_ })
            $checkpointLines = @($checkpointText -split '\r?\n')
            $named = @(for ($i = 0; $i -lt $checkpointLines.Count; $i++) {
                $line = $checkpointLines[$i]
                if ($line -match 'STOP[/\\]' -and @($leaves | Where-Object { $line.Contains($_) }).Count) { $i + 1 }
            })
            throw "AUTHORITY_ROLLOVER_CHECKPOINT_POINTERS: checkpoint line(s) $($named -join ', ') name stop-folder files a rollover does not have ($($leaves -join ', ')). Rewrite them through write-resume-checkpoint.ps1 to name STOP/next-operation-boundary.json and the originals it enumerates (equivalent under the current STOP), then install again."
        }
        $oldSources = @((Get-Ledger $RolloverDirectory).data.sources | ForEach-Object { [IO.Path]::GetFullPath([string]$_.path) })
        $stillRequired = @($after | Where-Object { [IO.Path]::GetFullPath($_.path) -in $oldSources } | ForEach-Object path)
        $report = [ordered]@{
            status = $(if ($CandidateOnly) { 'candidate' } else { 'installed' })
            rollover_directory = $RolloverDirectory
            checkpoint_candidate = $candidatePath
            read_set_originals = $after.Count
            read_set_chars = [long](@($after | ForEach-Object { [long]$_.chars }) | Measure-Object -Sum).Sum
            previous_source_records = $result.source_records
            previous_source_chars = $result.source_chars
            still_required_old_records = $stillRequired
            record_chars = $result.record_chars
            # New wording is guarded by the review's covers verdict; the preview lists every consolidated clause and what it replaces for Danny to read.
            consolidated_clauses = @((Get-Consolidations $RolloverDirectory).items | ForEach-Object { [ordered]@{ id = $_.id; replaces = $_.replaces; text = $_.text } })
        }
        if (-not $CandidateOnly) {
            # Append-only audit history: every dropped clause verbatim, with its source, why it is stale and
            # what superseded it. Evidence only: never read before an action, never discovered as authority.
            $historyPath = Join-Path $RunFolder 'authority-history.jsonl'
            $ledger = Get-Ledger $RolloverDirectory
            $already = (Test-Path -LiteralPath $historyPath) -and (Select-String -LiteralPath $historyPath -Pattern ('"ledger_sha256":"' + $ledger.sha256 + '"') -SimpleMatch -Quiet)
            if (-not $already) {
                $review = @{}
                $reviewPath = Join-Path $RolloverDirectory 'review.json'
                if (Test-Path -LiteralPath $reviewPath) {
                    $reviewText = (Read-Utf8 $reviewPath).Trim() -replace '^```(?:json)?\s*', '' -replace '\s*```$', ''
                    foreach ($v in @(($reviewText | ConvertFrom-Json -Depth 16).verdicts)) { $review[[string]$v.clause] = [string]$v.why }
                }
                $shaByPath = @{}; foreach ($s in $ledger.data.sources) { $shaByPath[[IO.Path]::GetFullPath([string]$s.path)] = $s.sha256 }
                $rolledAt = [datetime]::UtcNow.ToString('o')
                $consolidationText = @{}; foreach ($item in (Get-Consolidations $RolloverDirectory).items) { $consolidationText[$item.id] = $item.text }
                $rows = foreach ($clause in @($ledger.data.clauses | Where-Object decision -eq 'drop')) {
                    $row = [ordered]@{
                        rolled_at_utc = $rolledAt; rollover_directory = $RolloverDirectory; ledger_sha256 = $ledger.sha256
                        clause = $clause.id; heading = $clause.heading; text = $clause.text; reason = $clause.reason; superseded_by = $clause.evidence
                        reviewer_why = $review[[string]$clause.id]
                        sources = @($clause.sources | ForEach-Object { [ordered]@{ path = $_.path; locator = $_.locator; sha256 = $shaByPath[[IO.Path]::GetFullPath([string]$_.path)] } })
                    }
                    if ($clause.reason -eq 'consolidated') { $row.consolidated_into = $consolidationText[[string]$clause.evidence.consolidation] }
                    $row | ConvertTo-Json -Depth 12 -Compress
                }
                if (@($rows).Count) { [IO.File]::AppendAllText($historyPath, ((@($rows) -join "`n") + "`n"), $utf8) }
            }
            $report.history = $historyPath
            $write = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'write-resume-checkpoint.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath -ContentPath $candidatePath 2>&1
            if ($LASTEXITCODE -ne 0) { throw "AUTHORITY_ROLLOVER_CHECKPOINT: $($write -join ' ')" }
            $build = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'build-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath 2>&1
            if ($LASTEXITCODE -ne 0) { throw "AUTHORITY_ROLLOVER_DIGEST: $($build -join ' ')" }
            $verifyDigest = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'verify-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath 2>&1
            if ($LASTEXITCODE -ne 0) { throw "AUTHORITY_ROLLOVER_DIGEST_VERIFY: $($verifyDigest -join ' ')" }
            $report.checkpoint_write = ($write -join ' ')
        }
        $report | ConvertTo-Json -Depth 6 -Compress
    }
}
