# Closed-approval mode of roll-authority-forward; shares its clause ledger, compose,
# consolidation, review and verification functions. Never infer that a reason is stale.
. (Join-Path $PSScriptRoot 'approval-archive.ps1')
$script:ApprovalOriginCache = @{}

function Get-ClosedApprovalState {
    $path = Join-Path $RunFolder 'approvals.json'
    $document = ConvertFrom-DtApprovalJson (Read-Utf8 $path)
    $acceptancePath = Join-Path $RunFolder 'acceptance-rows.jsonl'
    $eventsPath = Join-Path $RunFolder 'jobs/events.jsonl'
    $accepted = @{}
    foreach ($line in [IO.File]::ReadLines($acceptancePath)) {
        if (-not $line.Trim()) { continue }
        $row = $line | ConvertFrom-Json -Depth 64
        $accepted[[string]$row.milestone_id] = ($row.accepted -eq $true)
    }
    $events = @([IO.File]::ReadLines($eventsPath) | Where-Object { $_.Trim() } | ConvertFrom-Json -Depth 32)
    $cursorMatch = [regex]::Match((Read-Utf8 $BuildStatePath), '(?m)^last_consumed_event_seq:\s*(\d+)\s*$')
    if (-not $cursorMatch.Success) { throw 'AUTHORITY_APPROVAL_CURSOR: checkpoint must name last_consumed_event_seq' }
    $cursor = [long]$cursorMatch.Groups[1].Value
    $eligible = [Collections.Generic.List[int]]::new()
    $openIndices = [Collections.Generic.List[int]]::new()
    for ($i = 0; $i -lt @($document.approvals).Count; $i++) {
        $receipt = $document.approvals[$i]
        if ($receipt.PSObject.Properties['archived_receipt']) { $null = Expand-DtApprovalReceipt $receipt $RunFolder; continue }
        if (-not $receipt.PSObject.Properties['approved_utc'] -or -not $receipt.approved_utc -or
            -not $receipt.PSObject.Properties['await_seq'] -or [long]$receipt.await_seq -le 0) { continue }
        if ($document.awaiting -and ($document.awaiting.operation -ceq $receipt.operation -or $document.awaiting.seq -eq $receipt.await_seq)) { continue }
        if ([string]$receipt.operation -notmatch '^(m\d+)-') { continue }
        $milestoneAccepted = $accepted.ContainsKey($Matches[1]) -and $accepted[$Matches[1]]
        if (-not $milestoneAccepted -and -not $IncludeConsumedOpenMilestone) { continue }
        $await = @($events | Where-Object { $_.seq -eq $receipt.await_seq -and $_.type -eq 'awaiting_danny' -and $_.reason -ceq ('operation ' + $receipt.operation) })
        $nextAwait = @($events | Where-Object { $_.seq -gt $receipt.await_seq -and $_.type -eq 'awaiting_danny' } | Sort-Object seq | Select-Object -First 1)
        $applied = @($events | Where-Object { $_.seq -gt $receipt.await_seq -and $_.seq -le $cursor -and
            (-not $nextAwait.Count -or $_.seq -lt $nextAwait[0].seq) -and $_.type -in @('approval_applied', 'continuation_requested') -and $_.reason -ceq ('approved ' + $receipt.operation) })
        if ($await.Count -eq 1 -and $applied.Count -eq 1) {
            $eligible.Add($i)
            if (-not $milestoneAccepted) { $openIndices.Add($i) }
        }
    }
    $closure = [ordered]@{ acceptance_sha256 = (Get-FileSha $acceptancePath); events_sha256 = (Get-FileSha $eventsPath); cursor = $cursor; indices = @($eligible) }
    if ($IncludeConsumedOpenMilestone) { $closure.include_consumed_open_milestone = $true }
    return [pscustomobject]@{ document = $document; closure = $closure; open_indices = @($openIndices); accepted = $accepted }
}

function Get-ClosedApprovalSources {
    $state = Get-ClosedApprovalState
    if (-not $state.closure.indices.Count -and -not $state.document.PSObject.Properties['authority_rollover']) { throw 'AUTHORITY_APPROVAL_NONE: no eligible decided, consumed approval (open milestones require -IncludeConsumedOpenMilestone)' }
    $sources = @((Join-Path $RunFolder 'approvals.json'))
    if ($state.document.PSObject.Properties['authority_rollover']) {
        $sources += [IO.Path]::GetFullPath((Join-Path $RunFolder ([string]$state.document.authority_rollover)))
    }
    $script:ClosedApprovalState = $state
    return [pscustomobject]@{ boundary = ''; sources = @($sources | Sort-Object -Unique) }
}

function Test-ApprovalMilestoneAccepted([string]$Milestone) {
    return $script:ClosedApprovalState.accepted.ContainsKey($Milestone) -and $script:ClosedApprovalState.accepted[$Milestone]
}

function Get-ApprovalClauseMilestones($Clause) {
    # Resolve every immutable receipt origin, not a mutable/deduplicated heading or
    # the milestone of the latest rollover. Consolidations retain all original scopes.
    foreach ($origin in @($Clause.sources)) {
        if ([string]$origin.locator -notmatch '^json:/approvals/(\d+)(?:/|$)') { 'unknown'; continue }
        $index = [int]$Matches[1]
        $path = Resolve-RunPath ([string]$origin.path)
        if ($path -eq (Join-Path $RolloverDirectory 'approvals-original.json') -and -not (Test-Path -LiteralPath $path)) { $path = Join-Path $RunFolder 'approvals.json' }
        if (-not (Test-Path -LiteralPath $path)) { 'unknown'; continue }
        if (-not $script:ApprovalOriginCache.ContainsKey($path)) { $script:ApprovalOriginCache[$path] = ConvertFrom-DtApprovalJson (Read-Utf8 $path) }
        $document = $script:ApprovalOriginCache[$path]
        if ($index -ge @($document.approvals).Count) { 'unknown'; continue }
        $receipt = Expand-DtApprovalReceipt $document.approvals[$index] $RunFolder
        if ([string]$receipt.operation -match '^(m\d+)-') { $Matches[1] } else { 'unknown' }
    }
}

function Test-ApprovalClauseDecision($Original, $Decision, $Ledger, $Consolidations) {
    if ($Decision.decision -eq 'carry') { return }
    if ($Decision.decision -ne 'drop') { 'AUTHORITY_APPROVAL_GUARD: approval authority must be carried or decided with evidence'; return }
    # Class guard intentionally errs toward carry. A consolidation preserves the
    # restriction under the existing independent covers verdict; it cannot discard it.
    $protected = '(?i)(?<![a-z0-9])(holds?|restrictions?|never|must\s+not|do\s+not|prohibit\w*|forbid\w*|post(?:ing)?|issuance|issu(?:e|ing)|e?[ _-]?mail|live[ _-]+writes?|source[ _-]+(?:collection|GET|fetch)|collect(?:ing)?[ _-]+sources?|job[ _-]+(?:activation|enable\w*)|auto[ _-]?approve|VM[ _-]?290|10903|10937|November|watermark|caps?|pins?)(?![a-z0-9])'
    $consolidated = $Decision.reason -ceq 'consolidated' -and $Decision.evidence -and $Decision.evidence.PSObject.Properties['consolidation']
    if ($Original.text -match $protected -and -not $consolidated) {
        'AUTHORITY_APPROVAL_HOLD: protected hold/restriction must be carried or preserved by a reviewed consolidation'
    }
    $open = @(Get-ApprovalClauseMilestones $Original | Where-Object { -not (Test-ApprovalMilestoneAccepted $_) })
    if (-not $open.Count) { return }
    if ($consolidated) {
        # Membership and covers are independently enforced by Test-Evidence/verify.
        return
    }
    $supersedes = $false
    if ($Decision.reason -ceq 'superseded' -and $Decision.evidence -and $Decision.evidence.PSObject.Properties['clause']) {
        $targets = @($Ledger.clauses | Where-Object { $_.id -ceq [string]$Decision.evidence.clause -and $_.id -cne $Original.id -and $_.decision -ceq 'carry' })
        $supersedes = $targets.Count -eq 1
    }
    if (-not $supersedes) { "AUTHORITY_APPROVAL_OPEN_MILESTONE: $($open -join ', ') is not accepted; require superseded evidence naming a carried clause or a covering consolidation" }
}

function Split-ClosedApprovalClauses([string]$Path, [string]$Text) {
    $document = ConvertFrom-DtApprovalJson $Text
    $originPath = Join-Path $RolloverDirectory 'approvals-original.json'
    # Metadata is preserved in the immutable snapshot and hydrated by dt-job. Unknown
    # fields stay authority: only this explicit transport/lifecycle allowlist is omitted.
    $metadata = @('operation','await_seq','run_id','build_state_path','requested_by','requested_pid','requested_utc','delegated_to','control_contract','approved_utc')
    foreach ($index in $script:ClosedApprovalState.closure.indices) {
        $receipt = $document.approvals[$index]
        $heading = "## Approval $($receipt.operation) (await_seq $($receipt.await_seq))"
        foreach ($property in $receipt.PSObject.Properties) {
            if ($property.Name -in $metadata) { continue }
            if ($property.Name -eq 'reason') {
                # Split at blank paragraphs only: no headings or list items may vanish.
                foreach ($part in ([regex]::Split([string]$property.Value, '(?:\r?\n)[ \t]*(?:\r?\n)') | Where-Object { $_.Length })) {
                    [pscustomobject]@{ text = $part; heading = $heading; origins = @([pscustomobject]@{ path = $originPath; locator = "json:/approvals/$index/reason" }); structural = $false; must_carry = ($index -in $script:ClosedApprovalState.open_indices) }
                }
            } else {
                [pscustomobject]@{ text = ('/approvals/' + $index + '/' + $property.Name + ': ' + (ConvertTo-Json -InputObject $property.Value -Depth 64 -Compress)); heading = $heading; origins = @([pscustomobject]@{ path = $originPath; locator = "json:/approvals/$index/$($property.Name)" }); structural = $false; must_carry = ($index -in $script:ClosedApprovalState.open_indices) }
            }
        }
    }
}

function Get-ApprovalCandidate([string]$Directory) {
    $ledger = Get-Ledger $Directory
    $document = ConvertFrom-DtApprovalJson (Read-Utf8 (Join-Path $RunFolder 'approvals.json'))
    $snapshot = Join-Path $Directory 'approvals-original.json'
    if ((Get-FileSha $snapshot) -cne @($ledger.data.sources | Where-Object path -eq (Join-Path $RunFolder 'approvals.json'))[0].sha256) { throw 'AUTHORITY_APPROVAL_SNAPSHOT: snapshot differs from prepare source' }
    foreach ($index in $ledger.data.approval_closure.indices) {
        $original = $document.approvals[$index]
        $document.approvals[$index] = [pscustomobject][ordered]@{
            operation = $original.operation; await_seq = $original.await_seq
            archived_receipt = [ordered]@{ path = (Get-RunRelative $snapshot); sha256 = (Get-FileSha $snapshot); index = $index }
        }
    }
    $document | Add-Member -NotePropertyName authority_rollover -NotePropertyValue (Get-RunRelative (Join-Path $Directory 'current-authority.md')) -Force
    $candidatePath = Join-Path $Directory 'approvals-candidate.json'
    Write-Utf8 $candidatePath ($document | ConvertTo-Json -Depth 64)
    return $candidatePath
}

function Get-ApprovalPreview([string]$Directory) {
    $candidatePath = Get-ApprovalCandidate $Directory
    $before = @(Get-AuthorityInventory -RunFolder $RunFolder -BuildStatePath $BuildStatePath)
    $beforeMandatory = @(Get-AuthorityMandatoryPaths $before $BuildStatePath)
    $after = @(Get-AuthorityInventory -RunFolder $RunFolder -BuildStatePath $BuildStatePath -ApprovalsCandidate $candidatePath)
    $mandatory = @(Get-AuthorityMandatoryPaths $after $BuildStatePath)
    $oldRecord = (Get-Ledger $Directory).data.sources | Where-Object { $_.path -ne (Join-Path $RunFolder 'approvals.json') } | ForEach-Object path
    $lost = @($beforeMandatory | Where-Object { $_ -notin $mandatory -and $_ -notin @($oldRecord) })
    if ($lost.Count) { throw "AUTHORITY_APPROVAL_LOST_READ: $($lost -join ', ')" }
    $markdown = Get-AuthorityMarkdown -RunFolder $RunFolder -Records $after -BuildStatePath $BuildStatePath
    $chars = $markdown.Length + (Read-Utf8 $BuildStatePath).Length
    foreach ($record in $after) { if ($record.path -in $mandatory) { $chars += $record.chars } }
    $ledger = (Get-Ledger $Directory).data
    return [ordered]@{ status = 'candidate'; approvals_candidate = $candidatePath; bootstrap_chars = $chars; ceiling_chars = $script:AuthorityReadCeilingChars
        within_ceiling = ($chars -le $script:AuthorityReadCeilingChars); archived_approvals = @($ledger.approval_closure.indices).Count
        carried_clauses = @($ledger.clauses | Where-Object decision -eq 'carry' | Select-Object id,text)
        dropped_clauses = @($ledger.clauses | Where-Object decision -eq 'drop' | Select-Object id,text,reason,evidence)
        consolidated_clauses = @((Get-Consolidations $Directory).items); checkpoint_unchanged = $true }
}

function Install-ClosedApprovals([string]$Directory) {
    # Use the same locks as dt-job's lifecycle writer. Validate again while holding them;
    # publication is one atomic approvals.json replacement (including its authority pointer).
    . (Join-Path $PSScriptRoot 'dt-job.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath
    Invoke-DtJobCoordinatorLocked -RunFolder $RunFolder -Action {
      Invoke-DtJobLocked -RunFolder $RunFolder -Action {
        $verified = Invoke-Verify $Directory
        if (-not $verified.pass) { throw ('AUTHORITY_APPROVAL_VERIFY: ' + ($verified.errors -join '; ')) }
        $preview = Get-ApprovalPreview $Directory
        if (-not $preview.within_ceiling) { throw "AUTHORITY_BOOTSTRAP_BUDGET: projected $($preview.bootstrap_chars) exceeds $($preview.ceiling_chars)" }
        # Archive snapshot was created with CreateNew at prepare; never rewrite it. The
        # history records installation, and the existing ledger retains every disposition.
        $history = [ordered]@{ operation = 'closed-approval-rollover'; ledger_sha256 = $verified.ledger_sha256; snapshot = (Get-RunRelative (Join-Path $Directory 'approvals-original.json')); rollover_directory = $Directory; rolled_at_utc = [datetime]::UtcNow.ToString('o') }
        [IO.File]::AppendAllText((Join-Path $RunFolder 'authority-history.jsonl'), (($history | ConvertTo-Json -Compress) + "`n"), $utf8)
        Write-DtJobAtomic -Path (Join-Path $RunFolder 'approvals.json') -Content (Read-Utf8 $preview.approvals_candidate)
        $build = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'build-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath 2>&1
        if ($LASTEXITCODE -ne 0) { throw "AUTHORITY_ROLLOVER_DIGEST: $($build -join ' ')" }
        $check = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'verify-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $BuildStatePath -PreferDigest 2>&1
        if ($LASTEXITCODE -ne 0) { throw "AUTHORITY_ROLLOVER_DIGEST_VERIFY: $($check -join ' ')" }
        $preview.status = 'installed'
        $preview | ConvertTo-Json -Depth 12 -Compress
      }
    }
}
