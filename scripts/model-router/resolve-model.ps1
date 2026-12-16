param(
    [Alias('Category')][string]$RouterResolveCliCategory,
    [Alias('Lane')][string]$RouterResolveCliLane,
    [Alias('Protected')][switch]$RouterResolveCliProtected,
    [Alias('EscalateFrom')][string]$RouterResolveCliEscalateFrom,
    [Alias('Difficulty')][ValidateSet('standard','hard')][string]$RouterResolveCliDifficulty = 'standard',
    [Alias('DifficultyReason')][string]$RouterResolveCliDifficultyReason,
    [Alias('RetryAtHardFrom')][string]$RouterResolveCliRetryAtHardFrom,
    [Alias('FrontierRequest')][string]$RouterResolveCliFrontierRequest,
    [Alias('Catalog')][object]$RouterResolveCliCatalog,
    [Alias('SkipModelCheck')][switch]$RouterResolveCliSkipModelCheck,
    [Alias('SendAlerts')][switch]$RouterResolveCliSendAlerts,
    [Alias('AfterRefusal')][ValidateSet('codex','claude')][string]$RouterResolveCliAfterRefusal,
    [Alias('RefusalText')][string]$RouterResolveCliRefusalText,
    [Alias('ResetAtUtc')][datetimeoffset]$RouterResolveCliResetAtUtc,
    [Alias('Diagnose')][ValidateSet('codex','claude')][string]$RouterResolveCliDiagnose,
    [Alias('ErrorTextPath')][string]$RouterResolveCliErrorTextPath,
    [Alias('Json')][switch]$RouterResolveCliJson
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'router-common.ps1')
. (Join-Path $PSScriptRoot 'router-ladder.ps1')
. (Join-Path $PSScriptRoot 'vendor-limits.ps1')
. (Join-Path $PSScriptRoot '../resolve-codex-model.ps1')
. (Join-Path $PSScriptRoot 'send-router-alert.ps1')

function Test-RouterCodexSelectable {
    param([object]$ParsedCatalog, [string]$Model)
    $row = @($ParsedCatalog.models | Where-Object { $_.PSObject.Properties['slug'] -and $_.slug -eq $Model } | Select-Object -First 1)
    if ($row.Count -eq 0) { return $false }
    # The shared ladder enforces visibility, retirement notices and slug rules. Isolate
    # one row so its newest-generation filter cannot hide an older valid candidate.
    $copy = $row[0] | ConvertTo-Json -Depth 20 | ConvertFrom-Json -Depth 20
    if ($copy.PSObject.Properties['description'] -and [string]$copy.description -match 'frontier') {
        $copy.description = '' # Explicit frontier candidates remain available to the router.
    }
    return (@(Get-CodexModelLadder -Catalog ([pscustomobject]@{ models = @($copy) })) -contains $Model)
}

function ConvertFrom-RouterClaudeModelScan {
    param([string[]]$Candidates)
    # Numeric runs stop before adjacent model ids or binary symbols. Validate the whole run:
    # family, positive integer major, optional 1-2 digit minor, optional real yyyyMMdd date.
    # In particular, an eight-digit date is never interpreted as a minor version.
    foreach ($candidate in $Candidates) {
        if ($candidate -cnotmatch '^claude-(haiku|sonnet|opus|fable)-[1-9][0-9]*(?:-(?:0|[1-9][0-9]?))?(?:-([0-9]{8}))?$') { continue }
        if ($Matches[2]) {
            $date = [datetime]::MinValue
            if (-not [datetime]::TryParseExact($Matches[2], 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$date)) { continue }
        }
        $candidate
    }
}

function Get-RouterClaudeShippedModels {
    # Discover numeric model ids in the native binary without swallowing adjacent ids/symbols.
    # Returns $null when unknown (no native CLI, a test
    # fake, or a read failure) so callers fail open. DT_ROUTER_CLAUDE_SHIPPED_MODELS (comma list) overrides.
    if ($null -ne $env:DT_ROUTER_CLAUDE_SHIPPED_MODELS) { return @($env:DT_ROUTER_CLAUDE_SHIPPED_MODELS -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    try {
        $cmd = Get-Command claude -ErrorAction Stop | Select-Object -First 1
        if ($cmd.CommandType -ne 'Application') { return $null }
        $item = Get-Item -LiteralPath ((Resolve-Path -LiteralPath $cmd.Source).Path) -ErrorAction Stop
        if ($item.LinkType) { $item = Get-Item -LiteralPath $item.ResolvedTarget -ErrorAction Stop }
        $key = "$($item.FullName)|$($item.LastWriteTimeUtc.Ticks)|$($item.Length)"
        # Version the parser contract as well as the binary identity. Old greedy scans can
        # otherwise hide shipped models indefinitely while the binary remains unchanged.
        $schemaVersion = 2
        $cachePath = Join-Path (Get-RouterStateDir) 'claude-cli-models.json'
        if (Test-Path -LiteralPath $cachePath) {
            try {
                $cached = Get-Content -LiteralPath $cachePath -Raw | ConvertFrom-Json
                if ($cached.PSObject.Properties['schema_version'] -and $cached.schema_version -eq $schemaVersion -and $cached.key -ceq $key) { return @($cached.models) }
            } catch { } # Corrupt/legacy caches must not suppress a fresh scan.
        }
        $grep = Get-Command grep -CommandType Application -ErrorAction Stop | Select-Object -First 1
        # Include provider -vN suffixes in the candidate so validation rejects the
        # whole provider id instead of inventing a retired unsuffixed Claude id.
        $candidates = @(& $grep.Source -aoE 'claude-(haiku|sonnet|opus|fable)-[0-9]+([.-][0-9]+)*(-v[0-9]+)?' -- $item.FullName)
        if ($LASTEXITCODE -gt 1) { return $null }
        $ids = @(ConvertFrom-RouterClaudeModelScan -Candidates $candidates | Sort-Object -Unique)
        if ($ids.Count -eq 0) { return $null }
        [IO.File]::WriteAllText($cachePath, (ConvertTo-Json -InputObject ([pscustomobject]@{ schema_version = $schemaVersion; key = $key; models = $ids }) -Depth 3), [Text.UTF8Encoding]::new($false))
        return $ids
    } catch { return $null }
}

function Get-RouterAgentAlias {
    # dt-review's Claude invoker takes a family alias, not a model id: map the router's
    # Claude pick (claude-<family>-...) to opus, sonnet, haiku, or fable. Null when the
    # model has no family alias.
    param([Parameter(Mandatory)][string]$Model)
    $match = [regex]::Match($Model.ToLowerInvariant(), '^claude-(opus|sonnet|haiku|fable)-')
    if (-not $match.Success) { return $null }
    return $match.Groups[1].Value
}

function Resolve-RouterEscalationAlias {
    param([string]$EscalateFrom, [string]$Lane)
    if ($Lane -ne 'claude' -or -not $EscalateFrom) { return $EscalateFrom }
    $family = ($EscalateFrom -replace '\[1m\]$','').ToLowerInvariant()
    if ($family -notin @('haiku','sonnet','opus','fable')) { return $EscalateFrom }
    $map = Get-RouterLadderMap
    $match = @($map.lanes.claude.ladder | Where-Object { (Get-RouterAgentAlias -Model $_.model) -eq $family } | Select-Object -First 1)
    if ($match.Count) { return [string]$match[0].model }
    return $EscalateFrom
}

function Complete-RouterResult {
    param([object]$Result, [string]$Job, [string]$RosterSource)
    $vendor = if ($Result.model -like 'claude-*') { 'claude' } elseif ($null -eq $Result.model) { $null } else { 'codex' }
    $Result.lane = $vendor
    $Result.agent_alias = if ($vendor -eq 'claude') { Get-RouterAgentAlias -Model $Result.model } else { $null }
    $Result | Add-Member -NotePropertyName status -NotePropertyValue $(if ($null -eq $Result.model) { 'wait' } else { 'ok' })
    $Result | Add-Member -NotePropertyName job -NotePropertyValue $Job
    $Result | Add-Member -NotePropertyName vendor -NotePropertyValue $vendor
    $Result | Add-Member -NotePropertyName roster_source -NotePropertyValue $RosterSource
    return $Result
}

function Get-RouterCategorySlots {
    # Validate the combined slots through the same job contract, retaining pins
    # and hard effort tiers. The caller decides whether to fall back or refuse.
    param([object]$Roster, [string]$Category)
    $job = Get-RouterCategoryJob $Category
    $candidate = $Roster | ConvertTo-Json -Depth 40 | ConvertFrom-Json -Depth 40
    $entry = $candidate.jobs.$job
    $effective = Get-RouterEffectiveSlots -Entry $entry -Category $Category
    $entry.PSObject.Properties.Remove('category_overrides')
    $entry.PSObject.Properties.Remove('tie_evidence')
    $shapeErrors = @()
    $replaced = $false
    foreach ($slot in @('first','backup')) {
        $entry.$slot = $effective.$slot
        $entry."${slot}_vendor" = $effective."${slot}_vendor"
        $pick = $Roster.categories.$Category
        if ($pick.PSObject.Properties[$slot] -and $pick.$slot -and $pick.PSObject.Properties["${slot}_effort"]) {
            if ($pick.$slot -isnot [string]) { $shapeErrors += 'ROSTER_MODEL_VENDOR: category model must be a string'; continue }
            if ($pick."${slot}_effort" -isnot [string]) { $shapeErrors += 'ROSTER_EFFORT: category effort must be a string'; continue }
            if (Test-RouterFrontierModel -Model $pick.$slot) { $shapeErrors += 'ROSTER_FRONTIER: category frontier requires an approved request'; continue }
            $replaced = $true
            $entry.$slot = $pick.$slot
            $generation = Get-RouterModelGeneration -Model $pick.$slot
            $entry."${slot}_vendor" = if ($generation) { if ($generation.vendor -eq 'gpt') { 'codex' } else { $generation.vendor } } else { $null }
            $entry."${slot}_effort" = $pick."${slot}_effort"
            $tiers = $entry.PSObject.Properties["${slot}_efforts"]
            if ($tiers) { $tiers.Value.standard = $pick."${slot}_effort" }
        }
    }
    $errors = @($shapeErrors) + @(Test-RouterRoster -Roster $candidate | Where-Object { $_ -notlike 'ROSTER_MODEL_CAP:*' })
    return [pscustomobject]@{entry=$entry;errors=$errors;replaced=$replaced}
}

function Resolve-RouterRosterPick {
    param([object]$Read, [string]$Category, [string]$Lane, [bool]$IsProtected, [string]$EscalateFrom, [object]$Catalog, [string]$Difficulty = 'standard', [string]$RetryAtHardFrom, [bool]$SkipClaudeShippedCheck)
    $job = Get-RouterCategoryJob -Category $Category
    if ($IsProtected -and $job -eq 'fast') { $job = 'coder' }
    $entry = $Read.roster.jobs.$job
    $tieDifficulty = if ($entry.PSObject.Properties['first_efforts'] -or $entry.PSObject.Properties['backup_efforts']) { $Difficulty } else { 'standard' }
    $effective = Get-RouterEffectiveSlots -Entry $entry -Category $Category
    $first = [pscustomobject]@{ model=$effective.first; vendor=$effective.first_vendor; effort=$(Get-RouterTierEffort -Entry $entry -Slot first -Difficulty $Difficulty) }
    $backup = if ($null -ne $effective.backup) { [pscustomobject]@{ model=$effective.backup; vendor=$effective.backup_vendor; effort=$(Get-RouterTierEffort -Entry $entry -Slot backup -Difficulty $Difficulty) } } else { $null }
    $categoryErrors = @()
    $categoryUsed = $false
    if ($Category -ne 'image-generation' -and $Category -cin @(Get-RouterDispatchCategories) -and -not ($IsProtected -and (Get-RouterCategoryJob $Category) -eq 'fast') -and $Read.roster.PSObject.Properties['categories']) {
        $categoryEntry = $Read.roster.categories.PSObject.Properties[$Category]
        if ($categoryEntry -and $categoryEntry.Value) {
            $validated = Get-RouterCategorySlots -Roster $Read.roster -Category $Category
            $categoryErrors = @($validated.errors)
            if (-not $categoryErrors.Count) {
                $categoryUsed = $validated.replaced
                $first = [pscustomobject]@{model=$validated.entry.first;vendor=$validated.entry.first_vendor;effort=(Get-RouterTierEffort $validated.entry first $Difficulty)}
                $backup = [pscustomobject]@{model=$validated.entry.backup;vendor=$validated.entry.backup_vendor;effort=(Get-RouterTierEffort $validated.entry backup $Difficulty)}
            }
        }
    }
    $quotaWait = $false
    $chosen = $first
    $other = $backup
    $reason = "roster job $job first choice"
    $tieReason = $null
    $alerts = [System.Collections.Generic.List[string]]::new()
    foreach ($errorText in $categoryErrors) { $alerts.Add($errorText) }
    if ($Lane -and $Lane -ne $first.vendor) { $chosen = $backup; $other = $first; $reason = "roster job $job lane $Lane" }
    if ($EscalateFrom -and -not $Lane) {
        $sourceVendor = if ($EscalateFrom -like 'gpt-*') { 'codex' } elseif ($EscalateFrom -like 'claude-*' -or $EscalateFrom -match '^(haiku|sonnet|opus|fable)(\[1m\])?$') { 'claude' } else { $null }
        $target = if ($first.vendor -eq $sourceVendor) { $first } else { $backup }
        if ($sourceVendor -and $chosen -and $target -and $chosen.vendor -ne $sourceVendor) { $other = $chosen; $chosen = $target }
    }
    if ($RetryAtHardFrom) {
        $vendor = if ($RetryAtHardFrom -like 'gpt-*') { 'codex' } elseif ($RetryAtHardFrom -like 'claude-*' -or $RetryAtHardFrom -match '^(haiku|sonnet|opus)(\[1m\])?$') { 'claude' } else { throw 'RETRY_MODEL_INVALID' }
        if ($Lane -and $Lane -ne $vendor) { throw 'RETRY_LANE_CONFLICT' }
        $target = if ($first.vendor -eq $vendor) { $first } else { $backup }
        $from = Resolve-RouterEscalationAlias -EscalateFrom $RetryAtHardFrom -Lane $vendor
        $map = Get-RouterLadderMap
        $allowed = @($map.lanes.$vendor.ladder | Where-Object { -not $_.frontier } | ForEach-Object { $_.model }) + @($target.model)
        if ($from -notin $allowed) { throw 'RETRY_MODEL_INVALID' }
        $chosen = [pscustomobject]@{model=$from;vendor=$vendor;effort=$target.effort}
        $other = if ($vendor -eq $first.vendor) { $backup } else { $first }
        $reason = if (-not $entry.PSObject.Properties['first_efforts'] -and -not $entry.PSObject.Properties['backup_efforts']) { "Retry: same model $from; tiers are not set, effort unchanged." } else { "Retry: same model $from at hard effort." }
    }
    if ($null -eq $chosen) { $reason = 'No Claude image model is available.' }
    $localCatalog = $Catalog
    if ($null -eq $localCatalog) { try { $localCatalog = Get-CodexModelCatalog } catch { $localCatalog = $null } }
    if ($chosen -and -not $Lane -and -not $EscalateFrom -and -not $RetryAtHardFrom) {
        $marks = @(Read-RouterJsonArray -Path (Join-Path (Get-RouterStateDir) 'drift-marks.json') | Where-Object { $_.PSObject.Properties['model'] -and $_.PSObject.Properties['job'] -and $_.model -eq $chosen.model -and $_.job -eq $job })
        if ($marks.Count) {
            if ($other) { $old = $chosen; $chosen = $other; $other = $old; $reason = "Backup used: $($old.model) drifting." }
            else { $alerts.Add("roster-drift-no-backup:$($chosen.model)"); $reason = "Roster model $($chosen.model) drifting; no backup available." }
        }
    } elseif ($chosen -and $Lane) {
        $marks = @(Read-RouterJsonArray -Path (Join-Path (Get-RouterStateDir) 'drift-marks.json') | Where-Object { $_.PSObject.Properties['model'] -and $_.PSObject.Properties['job'] -and $_.model -eq $chosen.model -and $_.job -eq $job })
        if ($marks.Count) { $reason = "Wait: $($chosen.model) drifting on constrained lane $Lane."; $chosen = $null }
    }
    if ($chosen -and $EscalateFrom) {
        $sourceVendor = if ($EscalateFrom -like 'gpt-*') { 'codex' } elseif ($EscalateFrom -like 'claude-*' -or $EscalateFrom -match '^(haiku|sonnet|opus|fable)(\[1m\])?$') { 'claude' } else { $null }
        $source = if ($Lane -and $sourceVendor -and $sourceVendor -ne $Lane) { $chosen.model } else { $EscalateFrom }
        $from = Resolve-RouterEscalationAlias -EscalateFrom $source -Lane $chosen.vendor
        $map = Get-RouterLadderMap
        $ids = @($map.lanes.($chosen.vendor).ladder | Where-Object { -not $_.frontier } | ForEach-Object { [string]$_.model })
        $at = [array]::IndexOf($ids,$from)
        if ($at -ge 0) {
            if ($at -lt $ids.Count - 1) { $chosen = [pscustomobject]@{ model=$ids[$at + 1]; vendor=$chosen.vendor; effort=$chosen.effort }; $reason = "Escalation: one rung up from $from." }
            else { $chosen = [pscustomobject]@{ model=$from; vendor=$chosen.vendor; effort=$chosen.effort }; $reason = "Escalation: already at the top non-frontier model; same model retained." }
        }
    }
    $baselineModel = if ($chosen) { $chosen.model } else { $null }
    $evaluatedBlocks = @{}
    $resolvedReadings = @{}
    $baselineBlocked = $false
    $baselineBackupBlocked = $false
    if ($chosen -and (Get-Command Get-RouterVendorBlocked -ErrorAction SilentlyContinue)) {
        $baselineBlocked = Get-RouterVendorBlocked -Vendor $chosen.vendor -Category $Category -UsageReadings $resolvedReadings
        $evaluatedBlocks[$chosen.vendor] = $baselineBlocked
        if ($baselineBlocked -and -not $Lane -and $other) {
            $baselineBackupBlocked = Get-RouterVendorBlocked -Vendor $other.vendor -Category $Category -UsageReadings $resolvedReadings
            $evaluatedBlocks[$other.vendor] = $baselineBackupBlocked
        }
    }
    if (-not $categoryUsed -and $entry.PSObject.Properties['tie_evidence']) {
        $errorText = Get-RouterTieEvidenceError -Entry $entry -Evidence $entry.tie_evidence
        if ($errorText -cne 'TIE_BANK_UNAVAILABLE' -and (-not $entry.tie_evidence -or -not $entry.tie_evidence.PSObject.Properties['approved_at'] -or -not $entry.tie_evidence.approved_at)) { $errorText = 'Tie approval missing.' }
        if ($errorText -and $errorText -cne 'TIE_BANK_UNAVAILABLE') { $alerts.Add("roster-tie-invalid:$job") }
        elseif (-not $errorText -and $effective.first -ceq $entry.first -and $effective.backup -ceq $entry.backup -and $entry.tie_evidence.tier -ceq $tieDifficulty -and -not $Lane -and -not $EscalateFrom -and -not $RetryAtHardFrom) {
            $chosen = $first; $other = $backup
            $readings = @{}
            $labels = @()
            $fresh = $true
            foreach ($vendor in @($first.vendor,$backup.vendor)) {
                $reading = if ($resolvedReadings.ContainsKey($vendor)) { $resolvedReadings[$vendor] } else { Get-RouterCachedWeeklyUsage -Vendor $vendor }
                $readings[$vendor] = $reading
                $label = 'missing'
                if ($reading) {
                    try {
                        $age = ([datetimeoffset]::UtcNow - [datetimeoffset]$reading.observed_at_utc).TotalHours
                        $et = [TimeZoneInfo]::ConvertTime([datetimeoffset]$reading.observed_at_utc, [TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time'))
                        $label = "$(Format-RouterUsageText -Usage $reading) ($($et.ToString('yyyy-MM-dd h:mm:ss tt', [Globalization.CultureInfo]::InvariantCulture)) ET)"
                        if ($age -gt 6 -or $age -lt 0 -or $null -eq $reading.used_percent -or -not [double]::IsFinite([double]$reading.used_percent)) { $fresh = $false }
                    } catch { $fresh = $false; $label = 'invalid' }
                } else { $fresh = $false }
                $labels += "${vendor}: $label"
            }
            $outcome = 'first choice retained: stale or missing reading'
            if ($fresh) {
                $difference = [Math]::Round([decimal]$readings[$first.vendor].used_percent, 1, [MidpointRounding]::AwayFromZero) - [Math]::Round([decimal]$readings[$backup.vendor].used_percent, 1, [MidpointRounding]::AwayFromZero)
                $outcome = 'first choice retained: within 5 points'
                if ([Math]::Abs($difference) -gt 5) {
                    $outcome = 'first choice retained: lower weekly use'
                    if ($difference -gt 0) { $chosen = $backup; $other = $first; $outcome = 'backup selected: lower weekly use' }
                }
            }
            $reason = "Quota tie-break ($($labels -join '; ')): $outcome."
            $tieReason = $reason
        }
    }
    $selectedBlocked = $baselineBlocked
    $otherBlocked = $baselineBackupBlocked
    if ($tieReason) {
        # Apply drift to the starting choice selected by the tie.
        $marks = @(Read-RouterJsonArray -Path (Join-Path (Get-RouterStateDir) 'drift-marks.json') | Where-Object { $_.PSObject.Properties['model'] -and $_.PSObject.Properties['job'] -and $_.model -eq $chosen.model -and $_.job -eq $job })
        if ($marks.Count) {
            $old = $chosen; $chosen = $other; $other = $old
            $reason = "Selected $($chosen.model): $($old.model) drifting."
        }
        # A newly selected vendor gets the ordinary bounded block evaluation.
        if (-not $evaluatedBlocks.ContainsKey($chosen.vendor)) {
            $evaluatedBlocks[$chosen.vendor] = Get-RouterVendorBlocked -Vendor $chosen.vendor -Category $Category
        }
        $selectedBlocked = $evaluatedBlocks[$chosen.vendor]
        $otherBlocked = $false
        if ($selectedBlocked -and $other) {
            if (-not $evaluatedBlocks.ContainsKey($other.vendor)) {
                $evaluatedBlocks[$other.vendor] = Get-RouterVendorBlocked -Vendor $other.vendor -Category $Category
            }
            $otherBlocked = $evaluatedBlocks[$other.vendor]
        }
    }
    if ($chosen -and (Get-Command Get-RouterVendorBlocked -ErrorAction SilentlyContinue)) {
        if ($selectedBlocked) {
            $blockedVendor = $chosen.vendor
            $incident = @(Read-RouterJsonArray -Path (Join-Path (Get-RouterStateDir) 'vendor-blocks.json') | Where-Object { $_.vendor -eq $blockedVendor -and $_.PSObject.Properties['reason'] -and $_.reason -eq 'vendor_incident' })
            $blockDescription = if ($incident.Count) { 'under a vendor incident' } else { 'at its usage limit' }
            $blockReason = if ($incident.Count) { $blockDescription } else {
                $usage = if ($blockedVendor -eq 'codex') { Get-RouterCodexUsage } elseif ($resolvedReadings.ContainsKey($blockedVendor)) { $resolvedReadings[$blockedVendor] } else { Get-RouterCachedWeeklyUsage -Vendor $blockedVendor }
                "at its usage limit ($(Format-RouterUsageMessage -Vendor $blockedVendor -Usage $usage))"
            }
            if (-not $Lane -and $other -and -not $otherBlocked) { $chosen = $other; $reason = $(if ($tieReason) { "Selected $($chosen.model): $blockedVendor $blockReason." } else { "Backup used: $blockedVendor $blockReason." }) }
            else {
                $chosen = $null; $quotaWait = $true
                $quotaDetails = @($first, $backup | Where-Object { $null -ne $_ -and (-not $Lane -or $_.vendor -eq $Lane) } | ForEach-Object {
                    $u = if ($_.vendor -eq 'codex') { Get-RouterCodexUsage } elseif ($resolvedReadings.ContainsKey($_.vendor)) { $resolvedReadings[$_.vendor] } else { Get-RouterCachedWeeklyUsage -Vendor $_.vendor }
                    Format-RouterUsageMessage -Vendor $_.vendor -Usage $u
                })
                $reason = "Wait: $blockedVendor $blockDescription; no available model for $job. $($quotaDetails -join '; ')"
            }
        }
    }
    if ($chosen -and $chosen.vendor -eq 'codex' -and $Category -ne 'image-generation' -and $null -ne $localCatalog -and -not (Test-RouterCodexSelectable -ParsedCatalog $localCatalog -Model $chosen.model)) {
        # Older clients can overwrite the shared cache. Only an automatic cache
        # rejection gets one bounded current-CLI check; caller catalogs stay fixed.
        if ($null -eq $Catalog -and (-not $tieReason -or $chosen.model -ceq $baselineModel)) {
            try {
                $cli = Get-Command codex -CommandType Application,ExternalScript -ErrorAction Stop | Select-Object -First 1
                $freshCatalog = Update-CodexModelCatalog -CodexCliPath $cli.Source -TimeoutMs 15000
                # Evaluate the returned snapshot, never the race-prone cache file.
                if (Test-RouterCodexSelectable -ParsedCatalog $freshCatalog -Model $chosen.model) {
                    $localCatalog = $freshCatalog
                }
            } catch { # Keep the cached rejection and existing fallback on failure.
                if ($_.Exception.Message -like 'ROUTER_TEST_FAKE_CLI_REQUIRED*') { throw }
            }
        }
        if (-not (Test-RouterCodexSelectable -ParsedCatalog $localCatalog -Model $chosen.model)) {
            $unselectable = $chosen.model
            $alerts.Add("roster-model-unselectable:$unselectable")
            $fallbackBlocked = $false
            if (-not $Lane -and $other -and $other.vendor -ne 'codex') {
                $fallbackBlocked = (Get-Command Get-RouterVendorBlocked -ErrorAction SilentlyContinue) -and (Get-RouterVendorBlocked -Vendor $other.vendor -Category $Category)
            }
            if (-not $Lane -and $other -and $other.vendor -ne 'codex' -and -not $fallbackBlocked) {
                $chosen = $other; $reason = $(if ($reason -like 'Backup used:*drifting.') { "$reason Backup $unselectable unselectable; first choice used." } else { $(if ($tieReason) { "Selected $($chosen.model): $unselectable unselectable." } else { "Backup used: $unselectable unselectable." }) })
            } else { $chosen = $null; $reason = "Wait: $unselectable unselectable on constrained or unavailable lane." }
        }
    }
    if ($chosen -and $chosen.vendor -eq 'claude' -and -not $SkipClaudeShippedCheck) {
        $shipped = Get-RouterClaudeShippedModels
        if ($null -ne $shipped -and $shipped -cnotcontains $chosen.model) {
            # A Claude CLI update can drop an id the roster still names (claude-haiku-4-5-20251001, 2026-12-11).
            $unselectable = $chosen.model
            $alerts.Add("roster-model-unselectable:$unselectable")
            if (-not $Lane -and $other -and $other.vendor -ne 'claude') {
                $chosen = $other; $reason = $(if ($tieReason) { "Selected $($chosen.model): $unselectable not shipped by the installed Claude CLI." } else { "Backup used: $unselectable not shipped by the installed Claude CLI." })
            } else { $chosen = $null; $reason = "Wait: $unselectable not shipped by the installed Claude CLI on constrained or unavailable lane." }
        }
    }
    if ($tieReason -and $reason -cne $tieReason) { $reason = "Quota tie-break ($($labels -join '; ')). $reason" }
    $model = if ($chosen) { $chosen.model } else { $null }
    if ($effective.override_slots.Count) { $reason += " (category exception $Category)" }
    $result = [pscustomobject]@{ model=$model; agent_alias=$null; effort=$(if ($chosen) { $chosen.effort } else { $null }); category=$Category; lane=$null; protected=$IsProtected; reason=$reason; table_source=$null; table_date=$null; validation_error=$Read.validation_error; alerts=@($alerts.ToArray()); ranked=[object[]]@($model | Where-Object { $_ }) }
    $result | Add-Member -NotePropertyName category_override -NotePropertyValue ([bool]$effective.override_slots.Count)
    $result | Add-Member -NotePropertyName category_override_slots -NotePropertyValue @($effective.override_slots)
    $resume = if ($quotaWait) {
        $vendors = @($first, $backup | Where-Object { $null -ne $_ -and (-not $Lane -or $_.vendor -eq $Lane) } | ForEach-Object { $_.vendor })
        Get-RouterResumeAfter -Vendors $vendors
    } else { [pscustomobject]@{ resume_after_utc=$null; resume_after_source=$null; resume_after_et=$null } }
    foreach ($name in @('resume_after_utc','resume_after_source','resume_after_et')) {
        $result | Add-Member -NotePropertyName $name -NotePropertyValue $resume.$name
    }
    return (Complete-RouterResult -Result $result -Job $job -RosterSource $Read.source)
}

function Get-RouterFrontierRequestPath {
    param([string]$RequestId)
    if ($RequestId -cnotmatch '^[a-zA-Z0-9][a-zA-Z0-9_-]{0,79}$') { throw 'FRONTIER_REQUEST_ID_INVALID' }
    return Join-Path (Get-RouterStateDir) "frontier-requests/$RequestId.json"
}

function Read-RouterFrontierRequest {
    param([string]$RequestId)
    $path = Get-RouterFrontierRequestPath $RequestId
    if (-not (Test-Path -LiteralPath $path)) { throw 'FRONTIER_REQUEST_UNKNOWN' }
    try { $request = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -DateKind String -ErrorAction Stop } catch { throw 'FRONTIER_REQUEST_MALFORMED' }
    if ($request -isnot [pscustomobject]) { throw 'FRONTIER_REQUEST_MALFORMED' }
    foreach ($field in @('id','category','status','proposed_model','proposed_effort')) {
        if (-not $request.PSObject.Properties[$field]) { throw 'FRONTIER_REQUEST_INVALID' }
    }
    $map = Get-RouterLadderMap
    $job = Get-RouterCategoryJob $request.category
    if ($job -notin @('coder','deep-thinker')) { throw 'FRONTIER_REQUEST_INVALID' }
    # The legacy roster reader converts JSON timestamps; keep its validation
    # culture stable only for this frontier path.
    $priorCulture = [Globalization.CultureInfo]::CurrentCulture
    try {
        [Globalization.CultureInfo]::CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
        $vendor = (Get-RouterEffectiveSlots -Entry (Read-RouterRoster).roster.jobs.$job -Category $request.category).first_vendor
    } finally { [Globalization.CultureInfo]::CurrentCulture = $priorCulture }
    # A request filed before a newer release still names an approved frontier rung.
    $frontier = @($map.lanes.$vendor.ladder | Where-Object frontier | ForEach-Object { $_.model; if ($_.PSObject.Properties['ladder_model']) { $_.ladder_model } })
    if ($request.id -cne $RequestId -or $request.proposed_model -cnotin $frontier -or $request.proposed_effort -cne 'high' -or (Get-RouterCategoryJob $request.category) -notin @('coder','deep-thinker')) { throw 'FRONTIER_REQUEST_INVALID' }
    return $request
}

function Resolve-RouterFrontierRequest {
    param([string]$RequestId, [string]$Category, [string]$Lane, [bool]$IsProtected)
    $state = Get-RouterStateDir
    Use-RouterOutcomeMutex -StateDir $state -Action {
        $request = Read-RouterFrontierRequest $RequestId
        if ($request.category -cne $Category) { throw 'FRONTIER_REQUEST_CATEGORY_MISMATCH' }
        if ($request.PSObject.Properties['used_at'] -and $request.used_at) { throw 'FRONTIER_REQUEST_USED' }
        $model = $null
        switch -CaseSensitive ($request.status) {
            'pending' { $status='wait'; $reason="Frontier request $RequestId is pending; the piece waits." }
            'declined' { $status='declined'; $reason="Frontier request $RequestId was declined; decompose the piece." }
            'approved' {
                if (-not $request.PSObject.Properties['decided_at'] -or [string]::IsNullOrWhiteSpace($request.decided_at) -or -not $request.PSObject.Properties['approved_model'] -or $request.approved_model -cne $request.proposed_model) { throw 'FRONTIER_REQUEST_APPROVAL_INVALID' }
                $decided = [datetimeoffset]::MinValue
                if (-not [datetimeoffset]::TryParse([string]$request.decided_at,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::None,[ref]$decided)) { throw 'FRONTIER_REQUEST_APPROVAL_INVALID' }
                $model=[string]$request.proposed_model
                $vendor = if ($model -like 'claude-*') { 'claude' } else { 'codex' }
                if ($Lane -and $Lane -ne $vendor) { throw 'FRONTIER_REQUEST_LANE_MISMATCH' }
                $request.status='used'
                $request | Add-Member -NotePropertyName used_at -NotePropertyValue ([datetimeoffset]::UtcNow.ToString('o')) -Force
                $request | Add-Member -NotePropertyName reserved_at -NotePropertyValue ([datetimeoffset]::UtcNow.ToString('o')) -Force
                Write-RouterJsonAtomic (Get-RouterFrontierRequestPath $RequestId) $request
                $status='ok'; $reason="Approved frontier request $RequestId; one dispatch only."
            }
            'used' { throw 'FRONTIER_REQUEST_USED' }
            default { throw 'FRONTIER_REQUEST_INVALID' }
        }
        $vendor = if ($model -like 'claude-*') { 'claude' } elseif ($model) { 'codex' } else { $null }
        [pscustomobject]@{status=$status;model=$model;effort=$(if ($model) {'high'} else {$null});category=$Category;job=(Get-RouterCategoryJob $Category);lane=$vendor;vendor=$vendor;agent_alias=$(if ($vendor -eq 'claude') {Get-RouterAgentAlias $model} else {$null});protected=$IsProtected;difficulty='hard';reason=$reason;frontier_request=$RequestId;table_source=$null;table_date=$null;alerts=@()}
    }
}

function Resolve-RouterModel {
    param(
        [Parameter(Mandatory)][string]$Category,
        [ValidateSet('codex','claude')][string]$Lane,
        [switch]$Protected,
        [string]$EscalateFrom,
        [ValidateSet('standard','hard')][string]$Difficulty = 'standard',
        [string]$DifficultyReason,
        [string]$RetryAtHardFrom,
        [string]$FrontierRequest,
        [object]$Catalog,
        [switch]$SkipModelCheck,
        [switch]$SendAlerts,
        [switch]$ChatToStderr,
        [ValidateSet('codex','claude')][string]$AfterRefusal,
        [string]$RefusalText,
        [datetimeoffset]$ResetAtUtc,
        [ValidateSet('codex','claude')][string]$Diagnose,
        [string]$ErrorTextPath
    )
    if ($FrontierRequest) {
        if ($EscalateFrom -or $RetryAtHardFrom -or $AfterRefusal -or $Diagnose) { throw 'FRONTIER_REQUEST_ACTION_CONFLICT' }
        return Resolve-RouterFrontierRequest -RequestId $FrontierRequest -Category $Category -Lane $Lane -IsProtected ([bool]$Protected)
    }
    if ($RetryAtHardFrom) {
        if ($EscalateFrom) { throw 'RETRY_ESCALATION_CONFLICT' }
        $Difficulty = 'hard'
    }
    $Difficulty = $Difficulty.ToLowerInvariant()
    Test-RouterDifficulty -Difficulty $Difficulty -DifficultyReason $DifficultyReason
    $tieredJob = (Get-RouterCategoryJob -Category $Category) -in @('coder','deep-thinker') -or ($Protected -and $Category -eq 'mechanical')
    if ($RetryAtHardFrom -and -not $tieredJob) { throw 'RETRY_REQUIRES_TIERED_JOB' }
    if ($EscalateFrom -and $tieredJob -and $PSBoundParameters.ContainsKey('Difficulty') -and $Difficulty -ne 'hard') { throw 'ESCALATE_REQUIRES_HARD: retry the same model at hard first.' }
    if ($Diagnose) {
        if (-not $ErrorTextPath) { throw 'DIAGNOSE_ERROR_TEXT_PATH_REQUIRED: supply -ErrorTextPath with -Diagnose.' }
        $diagnosis = Resolve-RouterDispatchFailure -Vendor $Diagnose -ErrorText ([IO.File]::ReadAllText((Convert-Path -LiteralPath $ErrorTextPath)))
        if ($diagnosis.verdict -ne 'vendor_incident') { return $diagnosis }
        # Constrain the backup to the other vendor, including when drift would
        # otherwise select the failed vendor again. This is not quality escalation.
        $backupArgs = @{ Category=$Category; Lane=$(if ($Diagnose -eq 'codex') { 'claude' } else { 'codex' }); Protected=$Protected; Catalog=$Catalog; SkipModelCheck=$SkipModelCheck; SendAlerts=$SendAlerts; ChatToStderr=$ChatToStderr }
        if ($PSBoundParameters.ContainsKey('Difficulty') -or $RetryAtHardFrom) { $backupArgs.Difficulty = $Difficulty; $backupArgs.DifficultyReason = $DifficultyReason }
        $result = Resolve-RouterModel @backupArgs
        foreach ($name in @('verdict','detail','incident_id','checks')) {
            $result | Add-Member -NotePropertyName $name -NotePropertyValue $diagnosis.$name
        }
        return $result
    }
    # Fresh incident records block dispatch without any network check. Stale
    # records reuse the shared status cache and component-specific recovery logic.
    $now = [datetimeoffset](& $script:RouterDiagnosisClock)
    $staleVendors = @(Read-RouterJsonArray -Path (Join-Path (Get-RouterStateDir) 'vendor-blocks.json') | Where-Object {
        $_.PSObject.Properties['reason'] -and $_.reason -eq 'vendor_incident' -and
        ($now - [datetimeoffset]$_.blocked_at_utc).TotalSeconds -ge 300
    } | ForEach-Object { $_.vendor } | Select-Object -Unique)
    foreach ($vendor in $staleVendors) { $null = Resolve-RouterDispatchFailure -Vendor $vendor -ErrorText '' }
    $recorded = $null
    if ($AfterRefusal) {
        if ($Lane -eq $AfterRefusal) { throw 'AFTER_REFUSAL_LANE_CONFLICT: omit -Lane or choose the other vendor after a refusal.' }
        $blockArgs = @{ Vendor=$AfterRefusal; Reason='refusal' }
        if ($PSBoundParameters.ContainsKey('ResetAtUtc')) { $blockArgs.ResetAtUtc = $ResetAtUtc }
        elseif ($RefusalText) {
            $refusal = Test-RouterLimitRefusal -Vendor $AfterRefusal -Text $RefusalText
            if ($refusal.reset_at_utc) { $blockArgs.ResetAtUtc = [datetimeoffset]$refusal.reset_at_utc }
        }
        $recorded = Add-RouterVendorBlock @blockArgs
    }
    $rosterRead = Read-RouterRoster
    $result = Resolve-RouterRosterPick -Read $rosterRead -Category $Category -Lane $Lane -IsProtected ([bool]$Protected -or $Category -eq 'long-form-writing') -EscalateFrom $EscalateFrom -Catalog $Catalog -Difficulty $Difficulty -RetryAtHardFrom $RetryAtHardFrom -SkipClaudeShippedCheck ([bool]$SkipModelCheck)
    $entry = $rosterRead.roster.jobs.($result.job)
    $result | Add-Member -NotePropertyName difficulty -NotePropertyValue $(if ($tieredJob) { $Difficulty } else { $null })
    $result | Add-Member -NotePropertyName vendor_block_recorded -NotePropertyValue $recorded
    if ($rosterRead.source -eq 'default') {
        $alert = if (Test-Path -LiteralPath $rosterRead.path) {
            $errorText = if ($rosterRead.validation_error) { $rosterRead.validation_error } else { 'ROSTER_NOT_APPROVED: roster is not approved' }
            "router-roster-invalid: $errorText"
        } else { 'router-roster-missing' }
        $result.alerts = @($result.alerts) + @($alert)
    }
    if ($SendAlerts) { Send-RouterAlerts -Alerts @($result.alerts) -ChatToStderr:$ChatToStderr | Out-Null }
    return $result
}

function Get-RouterPicksSnapshot {
    $picks = [System.Collections.Generic.List[object]]::new()
    foreach ($category in @(Get-RouterDispatchCategories)) {
        foreach ($lane in $(if ($category -eq 'image-generation') { @('codex') } else { @('codex','claude') })) {
            foreach ($protected in @($false,$true)) {
                $pick = Resolve-RouterModel -Category $category -Lane $lane -Protected:$protected -SkipModelCheck
                $picks.Add([pscustomobject]@{ category = $category; lane = $lane; protected = $protected; model = $pick.model; effort = $pick.effort; reason = $pick.reason })
            }
        }
    }
    return @($picks.ToArray())
}

if ($MyInvocation.InvocationName -ne '.') {
    $resolveArgs = @{ Category = $RouterResolveCliCategory; Protected = $RouterResolveCliProtected; EscalateFrom = $RouterResolveCliEscalateFrom; Catalog = $RouterResolveCliCatalog; SkipModelCheck = $RouterResolveCliSkipModelCheck; SendAlerts = $RouterResolveCliSendAlerts; ChatToStderr = $RouterResolveCliJson }
    foreach ($name in @('Difficulty','DifficultyReason','RetryAtHardFrom','FrontierRequest')) { if ($PSBoundParameters.ContainsKey("RouterResolveCli$name")) { $resolveArgs[$name] = Get-Variable -Name "RouterResolveCli$name" -ValueOnly } }
    if ($PSBoundParameters.ContainsKey('RouterResolveCliLane')) { $resolveArgs.Lane = $RouterResolveCliLane }
    if ($PSBoundParameters.ContainsKey('RouterResolveCliAfterRefusal')) { $resolveArgs.AfterRefusal = $RouterResolveCliAfterRefusal }
    if ($PSBoundParameters.ContainsKey('RouterResolveCliRefusalText')) { $resolveArgs.RefusalText = $RouterResolveCliRefusalText }
    if ($PSBoundParameters.ContainsKey('RouterResolveCliResetAtUtc')) { $resolveArgs.ResetAtUtc = $RouterResolveCliResetAtUtc }
    if ($PSBoundParameters.ContainsKey('RouterResolveCliDiagnose')) { $resolveArgs.Diagnose = $RouterResolveCliDiagnose }
    if ($PSBoundParameters.ContainsKey('RouterResolveCliErrorTextPath')) { $resolveArgs.ErrorTextPath = $RouterResolveCliErrorTextPath }
    $result = Resolve-RouterModel @resolveArgs
    if ($RouterResolveCliJson) { $result | ConvertTo-Json -Depth 12 -Compress } else { $result }
}
