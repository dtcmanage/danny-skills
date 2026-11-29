param(
    [Parameter(Mandatory)][string]$ProjectPath,
    [string]$PromptPath = "",
    [string]$OutputPath = "",
    [ValidateSet('complex', 'standard', 'light')][string]$Tier = "standard",
    # Model-router category; when empty, -Tier maps to one (complex -> complex-coding protected,
    # standard -> routine-coding, light -> mechanical).
    [string]$Category = "",
    [switch]$Protected,
    # Retry after a failed attempt: the router moves one step up from this model.
    [string]$EscalateFrom = "",
    [ValidateSet('standard','hard')][string]$Difficulty = 'standard',
    [string]$DifficultyReason = "",
    [string]$RetryAtHardFrom = "",
    [string]$Model = "",
    [string]$SelectionReason = "",
    [string]$FrontierRequest = "",
    # Danny named this frontier -Model himself (model-routing.md rule 4); -SelectionReason quotes him.
    [switch]$ByNameRequest,
    [ValidateSet('low', 'medium', 'high', 'xhigh')][string]$Effort,
    [ValidateRange(1, 2147483647)][int]$Attempt = 1,
    [string]$ApprovalOperation = "",
    [string]$RunFolder = "",
    [ValidateRange(1000, 2147483647)][int]$TimeoutMs = 600000,
    # Vendor capacity is transient: retry the identical invocation after 5/10/20 minutes.
    # Milliseconds permit fast fixtures; an empty array disables capacity retries.
    [AllowEmptyCollection()][ValidateRange(0, 2147483647)][int[]]$CapacityBackoffMs = @(300000, 600000, 1200000),
    # Launch the child exactly once. A capacity wait, offline recovery or unexplained-failure retry would
    # relaunch it; with this switch each fails closed instead (failure_category single-dispatch-refused).
    [switch]$SingleDispatch,
    [switch]$Preflight,
    [switch]$ReadOnly,
    [switch]$ReadExtract,
    [ValidateRange(1,128)][int]$ReadMaxToolCalls = 24,
    [ValidateRange(1,64)][int]$ReadMaxTurns = 16,
    [ValidateRange(256,1000000)][int]$ReadMaxInputTokens = 750000,
    [ValidateRange(100,540000)][int]$ReadMaxMs = 300000,
    [switch]$Scrutiny,
    [switch]$AdHoc,
    [switch]$AllowOutputInProject,
    [switch]$ValidateOnly,
    [ValidateRange(1, 2147483647)][int]$MaxFixRounds = 2,
    [string]$CodexCliPath = "",
    [object]$DispatchContext,
    [object]$RouterResolution,
    [string]$LogicalTaskId,
    [string]$PriorDispatchId,
    # With -Json, stdout is exactly one JSON document; ROUTER_ALERT pages and diagnostics go to stderr.
    # Capture them apart (1>result.json 2>stderr.log); never merge with 2>&1 before parsing.
    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot 'read-worker-bounds.ps1')
Assert-ReadWorkerLane -ReadExtract ([bool]$ReadExtract) -AdHoc ([bool]$AdHoc) -ReadOnly ([bool]$ReadOnly) -Preflight ([bool]$Preflight) -Scrutiny ([bool]$Scrutiny) -Parameters $PSBoundParameters
. (Join-Path $PSScriptRoot 'worker-verification.ps1')
if ($env:DT_JOB_DIR) {
    $jobRunFolder = Split-Path -Parent (Split-Path -Parent $env:DT_JOB_DIR)
    if ($RunFolder -and [IO.Path]::GetFullPath($RunFolder) -ne [IO.Path]::GetFullPath($jobRunFolder)) {
        throw 'ATTEMPT_APPROVAL_REQUIRED: -RunFolder differs from the current dt-job run.'
    }
    $RunFolder = $jobRunFolder
}
Assert-WorkerAttemptApproval -RequestedAttempt $Attempt -ApprovalName $ApprovalOperation -ApprovalRunFolder $RunFolder



if ($Scrutiny -and -not $ReadOnly) { throw 'SCRUTINY_REQUIRES_READ_ONLY' }

function Resolve-SkillRepoRoot {
    $scriptDir = Split-Path -Parent $PSCommandPath
    $skillRoot = Split-Path -Parent $scriptDir
    $original = (Resolve-Path -LiteralPath $skillRoot).Path
    $cursor = Get-Item -LiteralPath $original
    while ($null -ne $cursor) {
        $resolved = $null
        try { $resolved = $cursor.ResolveLinkTarget($true) } catch { }
        if ($resolved) {
            $suffix = [System.IO.Path]::GetRelativePath($cursor.FullName, $original)
            $skillRoot = if ($suffix -eq '.') { $resolved.FullName } else { Join-Path $resolved.FullName $suffix }
            break
        }
        $cursor = $cursor.Parent
    }
    return (Split-Path -Parent (Split-Path -Parent $skillRoot))
}

$repoRoot = Resolve-SkillRepoRoot
. (Join-Path $repoRoot 'scripts/model-router/dispatch-evidence.ps1')
. (Join-Path $repoRoot 'scripts/model-router/dispatch-signal-guard.ps1')
$null = Register-DispatchSignalGuard
$routerPick = $null
trap { $failureRecord = $_; if (Get-Command Exit-RouterFrontierFailure -ErrorAction SilentlyContinue) { Exit-RouterFrontierFailure -FailureRecord $failureRecord }; throw $failureRecord }
$DispatchContext = New-RouterDispatchContext -Context $DispatchContext -PromptPath $PromptPath -AdHoc:$AdHoc -Preflight:$Preflight -Project $ProjectPath -Category $Category -Attempt $Attempt -LogicalTaskId $LogicalTaskId -PriorDispatchId $PriorDispatchId -RequestedModel $Model -OverrideReason $(if ($Model) { $SelectionReason }) -ByNameQuote $(if ($ByNameRequest) { Get-RouterByNameQuote -Model $Model -SelectionReason $SelectionReason })

# Report shape (v3, with v2 accepted and flagged) is shared with the other wrapper.
. (Join-Path $PSScriptRoot 'report-contract.ps1')
. (Join-Path $PSScriptRoot 'worker-process-tree.ps1')

function Get-CodexCliPath {
    if (-not [string]::IsNullOrWhiteSpace($CodexCliPath)) {
        if (-not (Test-Path -LiteralPath $CodexCliPath)) {
            throw "CODEX_INVOKE_FAIL: codex CLI override not found: $CodexCliPath"
        }
        return (Resolve-Path -LiteralPath $CodexCliPath).Path
    }

    # Prefer the npm shim because it is the actively updated CLI on this host;
    # a separately installed native codex.exe may lag several releases.
    $candidates = Get-Command codex.ps1, codex.cmd, codex, codex.exe -ErrorAction SilentlyContinue
    foreach ($cmd in $candidates) {
        if ($cmd -and $cmd.CommandType -in @('Application', 'ExternalScript')) {
            return $cmd.Source
        }
    }
    throw "CODEX_INVOKE_FAIL: unable to locate codex CLI executable."
}

if ($env:DT_ROUTER_TEST_FAKE_CLI_ROOT) { Assert-RouterTestCliPath -Path (Get-CodexCliPath) }

if (-not (Test-Path -LiteralPath $ProjectPath -PathType Container)) {
    throw "CODEX_INVOKE_FAIL: project path not found: $ProjectPath"
}
$projectRoot = (Resolve-Path -LiteralPath $ProjectPath).Path
if ($AdHoc -and -not [string]::IsNullOrWhiteSpace($OutputPath)) {
    $OutputPath = [IO.Path]::GetFullPath($OutputPath)
    $projectPrefix = [IO.Path]::GetFullPath($projectRoot).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $AllowOutputInProject -and ($OutputPath.Equals($projectPrefix.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase) -or $OutputPath.StartsWith($projectPrefix, [StringComparison]::OrdinalIgnoreCase))) {
        throw 'CODEX_OUTPUT_IN_PROJECT: -AdHoc -OutputPath must be outside -ProjectPath; pass -AllowOutputInProject to opt in.'
    }
}
# Outcome rows name the canonical repo (the main checkout's folder), also when building in a linked worktree.
$outcomeRepo = Split-Path -Leaf $projectRoot
$commonGitDir = @(& git -C $projectRoot rev-parse --path-format=absolute --git-common-dir 2>$null)
if ($LASTEXITCODE -eq 0 -and $commonGitDir.Count -and $commonGitDir[0]) { $outcomeRepo = Split-Path -Leaf (Split-Path -Parent ([string]$commonGitDir[0]).Trim()) }
$gitProbe = & git -C $projectRoot rev-parse --show-toplevel 2>&1
if ($LASTEXITCODE -ne 0) {
    throw "CODEX_INVOKE_FAIL: project path is not a git repo: $projectRoot`n$($gitProbe -join "`n")"
}

if (-not $Preflight -and -not $Effort) {
    [Console]::Error.WriteLine('CODEX_INVOKE_FAIL: substantive invocation requires -Effort.')
    exit 1
}

# A fresh milestone worktree has no node_modules or venv: install them from its lockfiles before the worker runs.
if (-not $Preflight -and -not $AdHoc) {
    $depsRaw = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'prepare-worktree-deps.ps1') -ProjectPath $projectRoot -Json 2>&1
    if ($LASTEXITCODE -ne 0) {
        [Console]::Error.WriteLine('CODEX_INVOKE_FAIL: DEPS_INSTALL_FAIL (environment; consumes no attempt): ' + ($depsRaw -join "`n"))
        exit 1
    }
}

$runPinVendor = $env:DT_BUILD_RUN_PIN_VENDOR
$runPinModel = $env:DT_BUILD_RUN_PIN_MODEL
$runPinActive = -not [string]::IsNullOrWhiteSpace($runPinVendor)
$selectionSuffix = ''
if (-not $Preflight -and $SelectionReason -match '[\r\n]') { throw 'CODEX_INVOKE_FAIL: -SelectionReason must be one line.' }
if ($runPinActive) {
    $pinFailure = if ($runPinVendor -ine 'codex') {
        'CODEX_INVOKE_FAIL: RUN_PIN_VENDOR: run is pinned to ' + $runPinVendor + ' (' + $runPinModel + '); codex wrapper refused.'
    } elseif (-not [string]::IsNullOrWhiteSpace($Model) -and $Model -cne $runPinModel) {
        'CODEX_INVOKE_FAIL: RUN_PIN_MODEL: run is pinned to ' + $runPinModel + '; explicit model ' + $Model + ' refused.'
    } elseif ([string]::IsNullOrWhiteSpace($runPinModel)) {
        'CODEX_INVOKE_FAIL: RUN_PIN_MODEL: run pin model is missing.'
    } else { $null }
    if ($pinFailure) {
        if (-not $ValidateOnly -and -not [string]::IsNullOrWhiteSpace($OutputPath)) {
            $pinProvenance = [ordered]@{
                approval_operation = $ApprovalOperation; attempt = $Attempt
                pass = $false; preflight = [bool]$Preflight; lane = 'codex'; vendor = 'codex'; tier = $Tier; effort = $Effort
                category = $Category; requested_model = $Model; resolved_model = $null
                router_reason = 'run pin'; selection_reason = $SelectionReason
                output_path = $OutputPath; failure_category = 'environment'; termination_reason = $pinFailure
                dispatched_at_utc = [datetimeoffset]::UtcNow.ToString('o')
            }
            $pinPath = [IO.Path]::GetFullPath("$OutputPath.provenance.json")
            New-Item -ItemType Directory -Path (Split-Path -Parent $pinPath) -Force | Out-Null
            Write-RouterDispatchEvidence -Path $pinPath -Record ([pscustomobject]$pinProvenance) -Context $DispatchContext -Phase wait
        }
        throw $pinFailure
    }
    $Model = $runPinModel
    $selectionSuffix = if ([string]::IsNullOrWhiteSpace($SelectionReason)) { '' } else { '; run pin ' + $runPinModel }
    $SelectionReason = if ([string]::IsNullOrWhiteSpace($SelectionReason)) { 'run pin' } else { $SelectionReason.Trim() + $selectionSuffix }
}

if (-not $Preflight) {
    if ([string]::IsNullOrWhiteSpace($PromptPath) -or -not (Test-Path -LiteralPath $PromptPath -PathType Leaf)) {
        throw "CODEX_INVOKE_FAIL: substantive invocation requires an existing -PromptPath."
    }
    if ([string]::IsNullOrWhiteSpace($OutputPath)) {
        throw "CODEX_INVOKE_FAIL: substantive invocation requires -OutputPath."
    }
    $PromptPath = (Resolve-Path -LiteralPath $PromptPath).Path
    $OutputPath = [System.IO.Path]::GetFullPath($OutputPath)
    $promptText = Get-Content -Raw -LiteralPath $PromptPath
    . (Join-Path $repoRoot 'scripts/worker-session.ps1')
    $promptText += "`n$(Get-WorkerSessionRule)`n"
    if (-not $AdHoc) {
        . (Join-Path $PSScriptRoot 'worker-attempt-prompt.ps1')
        try { $promptText = Get-WorkerAttemptPrompt -Text $promptText -Attempt $Attempt }
        catch { throw "CODEX_INVOKE_FAIL: $($_.Exception.Message)" }
    }
    . (Join-Path $PSScriptRoot 'worker-standing-rules.ps1')
    $fixRoundRule = if (-not $ReadOnly -and -not $ReadExtract) { Get-WorkerFixRoundRule -MaxFixRounds $MaxFixRounds }
    $hardwareRule = Get-WorkerHardwareRule
    if ($AdHoc) {
        if (-not $ReadExtract) { $promptText += "`n- $(Get-WorkerEnvironmentRule -ReadOnly:$ReadOnly)`n" }
        $promptFolder = Split-Path -Parent $PromptPath
        # Workers never see where the prompt came from; refuse sibling references that cannot resolve.
        $siblingPattern = '(?i)[`"'']?([\w.-]+\.[a-z0-9]{1,8})[`"'']?\s*\((?:beside|next to|alongside) this prompt\)'
        $missingSiblings = @([regex]::Matches($promptText, $siblingPattern) | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique | Where-Object { -not (Test-Path -LiteralPath (Join-Path $promptFolder $_) -PathType Leaf) })
        if ($missingSiblings.Count) { throw "CODEX_PROMPT_SIBLING_MISSING: referenced beside the prompt but absent from ${promptFolder}: $($missingSiblings -join ', ')" }
        $promptText += "`nStanding execution rules:`n- This prompt file is $PromptPath. Resolve files described as beside, next to, or alongside this prompt against its folder: $promptFolder`n$(if ($fixRoundRule) { "- $fixRoundRule`n" })- $hardwareRule`n"
    }
    elseif (-not $ReadOnly -and $PSBoundParameters.ContainsKey('MaxFixRounds')) {
        $rulePattern = '(?m)^- Run the full named test selection[^\r\n]*'
        if ($promptText -match $rulePattern) { $promptText = [regex]::Replace($promptText, $rulePattern, { param($match) '- ' + $fixRoundRule }) }
        else { $promptText += "`nStanding execution rules:`n- $fixRoundRule`n" }
    }
    # Pasted sources, evidence packets and histories have pushed review prompts past Codex's
    # 1,048,576-character cap. Refuse well below it, before anything is dispatched.
    $maxPromptChars = 400000
    $limitText = [System.Environment]::GetEnvironmentVariable('DT_BUILD_PROMPT_MAX_CHARS')
    $parsedLimit = 0
    if ($limitText -and [int]::TryParse($limitText, [ref]$parsedLimit) -and $parsedLimit -gt 0) { $maxPromptChars = $parsedLimit }
    if ($promptText.Length -gt $maxPromptChars) {
        throw "CODEX_INVOKE_FAIL: PROMPT_TOO_LARGE: the prompt is $($promptText.Length) characters, over the $maxPromptChars limit. Pass file paths with sha256 pins and let the worker read and hash them itself; never paste sources, evidence packets or histories."
    }
    # An ad-hoc call (one-off delegated work outside a dt-build run) keeps routing, the usage ledger,
    # error classification and stall reporting, but its prompt and report carry no dt-build envelope.
    if ($AdHoc) {
        $promptRunId = 'adhoc'
        $promptChunkId = 'adhoc-' + [System.IO.Path]::GetFileNameWithoutExtension($PromptPath)
    }
    else {
        $runMatch = [regex]::Match($promptText, '(?m)^RUN_ID:\s*(.+?)\s*$')
        $chunkMatch = [regex]::Match($promptText, '(?m)^chunk_id:\s*(.+?)\s*$')
        if (-not $runMatch.Success -or -not $chunkMatch.Success) {
            throw "CODEX_INVOKE_FAIL: prompt must contain RUN_ID and chunk_id identity headers."
        }
        $promptRunId = $runMatch.Groups[1].Value.Trim()
        $promptChunkId = $chunkMatch.Groups[1].Value.Trim()
    }
    if ($SelectionReason -match '[\r\n]') {
        throw "CODEX_INVOKE_FAIL: -SelectionReason must be one line."
    }
    $SelectionReason = $SelectionReason.Trim()
    if ([string]::IsNullOrWhiteSpace($SelectionReason)) {
        throw "CODEX_INVOKE_FAIL: substantive invocation requires -SelectionReason. Report the selected model and this reason in chat before dispatch."
    }
    if ($SelectionReason.Length -gt 240) {
        throw "CODEX_INVOKE_FAIL: SELECTION_REASON_TOO_LONG: effective length $($SelectionReason.Length), suffix length $($selectionSuffix.Length), cap 240."
    }
}

function Get-ReadOnlyTreeSnapshot {
    # The project's state as comparable entries: git HEAD, status, tracked diff and untracked file contents, or for
    # a non-git folder every file's path, size and write time. Paths under -IgnoreDir (the wrapper's own
    # output folder) and any .dt-build folder are left out.
    param([Parameter(Mandatory)][string]$Root, [string]$IgnoreDir)
    $ignore = if ($IgnoreDir) { [System.IO.Path]::GetFullPath($IgnoreDir).TrimEnd('\', '/') } else { $null }
    # An output folder that contains the whole project would hide every change: ignore it only inside.
    $separator = [System.IO.Path]::DirectorySeparatorChar
    if ($ignore -and ([System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/') + $separator).StartsWith($ignore + $separator, [System.StringComparison]::OrdinalIgnoreCase)) { $ignore = $null }
    $skip = { param([string]$full) ($full -match '[\\/]\.dt-build([\\/]|$)') -or ($ignore -and $full.StartsWith($ignore, [System.StringComparison]::OrdinalIgnoreCase)) }
    # A fixed first entry keeps an empty folder's snapshot non-empty for Compare-Object.
    $parts = [System.Collections.Generic.List[string]]::new(); $parts.Add("root:$Root")
    # Collect the whole output: piping to Select-Object -First 1 stops git early and leaves a stale
    # $LASTEXITCODE on Linux, and indexing an empty result throws under strict mode (not a git tree).
    $topLines = @(& git -C $Root rev-parse --show-toplevel 2>$null)
    $topExit = $LASTEXITCODE
    $top = if ($topLines.Count) { [string]$topLines[0] } else { $null }
    if ($topExit -eq 0 -and $top) {
        $headLines = @(& git -C $Root rev-parse --verify -q HEAD 2>$null)
        $head = if ($headLines.Count) { [string]$headLines[0] } else { '' }
        $parts.Add("head:$head")
        foreach ($line in @(& git -C $Root -c core.quotepath=false status --porcelain=v1 --untracked-files=all 2>$null)) {
            if ($line.Length -lt 4) { continue }
            $rel = $line.Substring(3)
            $full = [System.IO.Path]::GetFullPath((Join-Path $top $rel))
            if (& $skip $full) { continue }
            $parts.Add($line)
            if ($line.StartsWith('??') -and (Test-Path -LiteralPath $full -PathType Leaf)) {
                try { $parts.Add((Get-FileHash -LiteralPath $full -Algorithm SHA256 -ErrorAction Stop).Hash) }
                catch {
                    $errorCause = $_.Exception
                    while ($errorCause.InnerException) { $errorCause = $errorCause.InnerException }
                    # Windows: access denied / sharing / lock violation. Linux and macOS: EPERM, EACCES, and the
                    # EAGAIN that .NET's emulated FileShare.None lock reports (11 on Linux, 35 on macOS).
                    $nativeCode = $errorCause.HResult -band 0xffff
                    if ($errorCause -isnot [UnauthorizedAccessException] -and
                        -not ($errorCause -is [IO.IOException] -and ($nativeCode -in @(5,32,33) -or (-not $IsWindows -and $nativeCode -in @(1,11,13,35))))) { throw }
                    $parts.Add("${rel}:unreadable")
                    [void]$script:readOnlyWarnings.Add("Read-only check could not verify contents of unreadable file: $rel")
                }
            }
        }
        if ($head) { $parts.Add('diff:' + ((& git -C $Root diff HEAD --no-ext-diff --binary 2>$null) -join "`n")) }
    }
    else {
        foreach ($f in @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction SilentlyContinue | Sort-Object FullName)) {
            if (& $skip $f.FullName) { continue }
            $parts.Add("$($f.FullName)|$($f.Length)|$($f.LastWriteTimeUtc.Ticks)")
        }
    }
    return @($parts)
}

function Get-CodexNeedsInputQuestion {
    # A worker that exits 0 but ends by asking for confirmation has stopped short, not finished.
    # Only the final paragraph is inspected, so questions quoted earlier in a report never match.
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $paragraphs = @([regex]::Split($Text.Trim(), '\r?\n[ \t]*\r?\n') | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if (-not $paragraphs.Count) { return $null }
    $final = ([string]$paragraphs[-1]).Trim()
    $askPattern = '(?i)\b(please confirm|confirm (the )?takeover|should i (proceed|continue)|shall i (proceed|continue)|awaiting your (confirmation|go-ahead|input|answer|reply|response|instructions|decision))\b'
    if ($final -notmatch $askPattern) { return $null }
    $flat = ($final -replace '\s+', ' ').Trim()
    if ($flat.Length -gt 300) { $flat = $flat.Substring(0, 297) + '...' }
    return $flat
}

function Get-CodexContinuationPreamble {
    # A retried dispatch starts a fresh Codex context; without this it treats the earlier attempt's
    # worktrees and commits as someone else's work and stops to ask for takeover (j-0171, 2026-10-21).
    param([Parameter(Mandatory)][int]$DispatchAttempt, [Parameter(Mandatory)]$Previous, [string]$StreamLogPath)
    $minutes = [Math]::Round(([double]$Previous.duration_ms) / 60000, 1)
    $category = if ($Previous.failure_category) { [string]$Previous.failure_category } else { 'failure' }
    $detail = if ($Previous.failure_detail) { [string]$Previous.failure_detail } else { "codex exec exited $($Previous.exit_code)" }
    $detail = ($detail -replace '\s+', ' ').Trim()
    $lines = @(
        "CONTINUATION: this is dispatch attempt $DispatchAttempt of the same job (same prompt). Attempt $($DispatchAttempt - 1) ran for $minutes minutes and ended with ${category}: $detail."
        'Any worktrees, branches, commits or files it created for this task are YOUR OWN prior work: inspect git status/log and the output/stream log first, keep valid work, and continue from where it stopped. Do not ask for takeover confirmation for artifacts this job created.'
    )
    if ($StreamLogPath) { $lines += "Previous attempt stream log: $StreamLogPath" }
    return ($lines -join "`n") + "`n`n"
}

function Get-ReadOnlyTreeChanges {
    # The snapshot entries that differ between two snapshots, at most five, for the violation message.
    param([string[]]$Before, [string[]]$After)
    $changed = @(Compare-Object -ReferenceObject @($Before) -DifferenceObject @($After) -CaseSensitive | ForEach-Object { [string]$_.InputObject })
    return @($changed | Select-Object -First 5)
}

$repoRoot = Resolve-SkillRepoRoot
. (Join-Path $repoRoot "scripts\resolve-codex-model.ps1")
. (Join-Path $repoRoot "scripts\model-router\resolve-model.ps1")
. (Join-Path $repoRoot "scripts\security\redact-secrets.ps1")
. (Join-Path $repoRoot "scripts\invoke-codex-process.ps1")
# Child-process test seam: replace diagnosis network/clock and offline sleep together.
$script:RouterDispatchSleep = {
    param([int]$Milliseconds)
    while ($Milliseconds -gt 0 -and -not (Get-DispatchSignalReceipt)) {
        $step = [Math]::Min(100, $Milliseconds)
        Start-Sleep -Milliseconds $step
        $Milliseconds -= $step
    }
}
if ($env:DT_BUILD_DISPATCH_SEAMS) {
    [Console]::Error.WriteLine('DT_BUILD_DISPATCH_SEAMS_ACTIVE')
    . $env:DT_BUILD_DISPATCH_SEAMS
}


$codexCli = Get-CodexCliPath
Assert-RouterTestCliPath -Path $codexCli
# No model names live here: refresh the live account catalog and let the shared model
# router pick for the chunk's category. -Model is an explicit override only.
try { $modelCatalog = if ($ValidateOnly) { Get-CodexModelCatalog } else { Update-CodexModelCatalog -CodexCliPath $codexCli } }
catch { throw "CODEX_INVOKE_FAIL: $($_.Exception.Message)" }
$modelLadder = @(Get-CodexModelLadder -Catalog $modelCatalog)
$workstation = if ($projectRoot -match '[/\\]_Claude-Workspace[/\\]([^/\\]+)') { $Matches[1] } else { $null }
$isProtected = [bool]$Protected
if ([string]::IsNullOrWhiteSpace($Category)) {
    $mappedCategory = ConvertTo-RouterCategoryFromTier -Tier $Tier
    $Category = $mappedCategory.category
    $isProtected = $isProtected -or $mappedCategory.protected
}
# A builder or reviewer chunk routinely runs past 10 minutes; killing it there throws its work away.
# Under dt-job (DT_JOB_ID set) a substantive call has no time limit: the runner records its activity and
# the coordinator's 10-minute check-ins decide what a stall means. Called directly without an explicit
# -TimeoutMs, coder work gets 45 minutes and deep-thinker work 30.
if ($env:DT_JOB_ID -and -not $Preflight) { $TimeoutMs = [int]::MaxValue }
elseif (-not $PSBoundParameters.ContainsKey('TimeoutMs')) {
    $timeoutJob = try { Get-RouterCategoryJob -Category $Category } catch { $null }
    $TimeoutMs = switch ($timeoutJob) { 'coder' { 2700000 } 'deep-thinker' { 1800000 } default { 600000 } }
}
try {
    $Difficulty = $Difficulty.ToLowerInvariant()
    if ($RetryAtHardFrom) { $Difficulty = 'hard' }
    Test-RouterDifficulty -Difficulty $Difficulty -DifficultyReason $DifficultyReason
    $routingDifficultyArgs = @{}
    if ($PSBoundParameters.ContainsKey('Difficulty') -or $PSBoundParameters.ContainsKey('DifficultyReason') -or $RetryAtHardFrom) { $routingDifficultyArgs = @{Difficulty=$Difficulty;DifficultyReason=$DifficultyReason} }
    $resolvedDifficulty = if ((Get-RouterCategoryJob -Category $Category) -in @('coder','deep-thinker') -or ($isProtected -and $Category -eq 'mechanical')) { $Difficulty } else { $null }
    $escalatedFrom = if ([string]::IsNullOrWhiteSpace($EscalateFrom)) { $null } else { $EscalateFrom.Trim() }

    Assert-RouterNamedModel -Model $Model -Resolution $RouterResolution -RequestId $FrontierRequest -ByNameRequest:$ByNameRequest -SelectionReason $SelectionReason
    if (-not $RouterResolution -and $FrontierRequest) { $RouterResolution = Get-RouterReservedFrontierPick -RequestId $FrontierRequest -Category $Category -Lane 'codex' -Protected $isProtected }
    $routerPick = if ($RouterResolution) { $RouterResolution } else {
        Resolve-RouterModel -Category $Category -Lane codex -FrontierRequest $FrontierRequest -Protected:$isProtected @routingDifficultyArgs -EscalateFrom $escalatedFrom -RetryAtHardFrom $RetryAtHardFrom -Catalog $modelCatalog -SendAlerts:(-not $Scrutiny -and -not $ValidateOnly) -ChatToStderr:$Json
    }
}
catch { throw "CODEX_INVOKE_FAIL: model router failed: $($_.Exception.Message)" }
if (Get-DispatchValue $routerPick 'difficulty') { $resolvedDifficulty = $routerPick.difficulty }
Assert-RouterNamedModel -Model $Model -Resolution $routerPick -RequestId $FrontierRequest -ByNameRequest:$ByNameRequest -SelectionReason $SelectionReason
if (Assert-RouterDispatchPick -Resolution $routerPick -Model $Model -RequestId $FrontierRequest -CallerResolution:([bool]$RouterResolution) -ByNameRequest:$ByNameRequest -SelectionReason $SelectionReason) { $SingleDispatch = $true }
if ($Model) { $named = Get-RouterNamedModel $Model; if ($named) { $Model = $named.model } }
$DispatchContext.category = $Category
if ($routerPick.status -eq 'wait' -and ([string]::IsNullOrWhiteSpace($Model) -or (Get-RouterVendorBlocked -Vendor codex))) {
    $waitReason = "ROUTER_WAIT: $($routerPick.reason)"
    if (-not $ValidateOnly -and -not [string]::IsNullOrWhiteSpace($OutputPath)) {
        $waitProvenance = [pscustomobject]@{
            approval_operation = $ApprovalOperation; attempt = $Attempt
            pass = $false; preflight = [bool]$Preflight; tier = $Tier; effort = $Effort; reasoning_effort = $Effort
            workstation = $workstation; dispatched_at_utc = [datetimeoffset]::UtcNow.ToString('o'); difficulty = $resolvedDifficulty; difficulty_reason = $(if ($resolvedDifficulty) { $DifficultyReason } else { $null }); retry_at_hard_from = $RetryAtHardFrom
            category = $Category; protected = [bool]$routerPick.protected; escalated_from = $escalatedFrom
            router_status = 'wait'; router_reason = $routerPick.reason
            router_table_source = $routerPick.table_source; router_table_date = $routerPick.table_date
            job = $routerPick.job; vendor = $routerPick.vendor
            requested_model = $Model; resolved_model = $null
            selection_reason = if ($Preflight) { $null } else { $SelectionReason }
            failure_category = 'environment'; termination_reason = $waitReason
        }
        $waitPath = [IO.Path]::GetFullPath("$OutputPath.provenance.json")
        New-Item -ItemType Directory -Path (Split-Path -Parent $waitPath) -Force | Out-Null
        Write-RouterDispatchEvidence -Path $waitPath -Record $waitProvenance -Context $DispatchContext -Phase wait
    }
    throw $waitReason
}
$isProtected = [bool]$routerPick.protected
$preferred = if ([string]::IsNullOrWhiteSpace($Model)) { $null } else { $Model }
if ($preferred) {
    $resolvedModel = Resolve-CodexModel -Category $Category -Protected:$isProtected -PreferredModel $preferred -Catalog $modelCatalog -Strict
    $routerReason = "Explicit -Model override; router pick was $($routerPick.model) ($($routerPick.reason))"
}
else {
    $resolvedModel = [string]$routerPick.model
    if (-not (Test-RouterCodexSelectable -ParsedCatalog $modelCatalog -Model $resolvedModel)) {
        throw "CODEX_INVOKE_FAIL: router pick '$resolvedModel' for category '$Category' is not selectable on this account ($($routerPick.reason))."
    }
    $routerReason = [string]$routerPick.reason
}
if ($Effort) { [void](Assert-CodexReasoningEffort -Model $resolvedModel -Effort $Effort -Catalog $modelCatalog -Strict) }
if ($ValidateOnly) {
    if ($Json) { [pscustomobject]@{ pass = $true; validate_only = $true; resolved_model = $resolvedModel; selection_reason = $SelectionReason; suffix_length = $selectionSuffix.Length } | ConvertTo-Json }
    else { 'VALIDATION_OK: no dispatch or reservation; model checks used the cached catalog.' }
    Undo-RouterFrontierReservation -Resolution $routerPick
    exit 0
}
if ($runPinActive) { $routerReason = 'run pin' }
$selectionLabel = $Category + $(if ($isProtected) { ', protected' } else { '' }) + $(if ($escalatedFrom) { ", escalated from $escalatedFrom" } else { '' })
$disclosureLine = if ($Preflight) { $null } else {
    "MODEL_SELECTION: $promptChunkId -> $resolvedModel ($selectionLabel, effort $Effort): $SelectionReason; router: $routerReason"
}
. (Join-Path $PSScriptRoot 'model-selection.ps1')
Publish-DtJobModelSelection -Line $disclosureLine -Model $resolvedModel -Vendor 'codex' -Effort $Effort


$temporaryOutput = $false
if ($Preflight -and [string]::IsNullOrWhiteSpace($OutputPath)) {
    $OutputPath = Join-Path ([System.IO.Path]::GetTempPath()) ("dt-build-codex-preflight-{0}.md" -f ([guid]::NewGuid().ToString('N')))
    $temporaryOutput = $true
}
$outputDir = Split-Path -Parent $OutputPath
if (-not [string]::IsNullOrWhiteSpace($outputDir)) {
    New-Item -ItemType Directory -Path $outputDir -Force | Out-Null
}

$prompt = if ($Preflight) {
    . (Join-Path $repoRoot 'scripts/worker-session.ps1')
    "Reply with the single word OK and nothing else. Do not inspect or modify files.`n$(Get-WorkerSessionRule)"
}
else {
    $promptText
}
$promptSha256 = if ($Preflight) {
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($prompt)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { [System.BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}
else {
    # prompt_sha256 stays the prompt file's bytes (runs seal it); appended standing rules get their own hash.
    (Get-FileHash -LiteralPath $PromptPath -Algorithm SHA256).Hash.ToLowerInvariant()
}
$dispatchedPromptSha256 = if ($Preflight) { $promptSha256 } else {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([System.Text.UTF8Encoding]::new($false).GetBytes($prompt))).ToLowerInvariant()
}
if ($ReadExtract) {
    $readResult = Invoke-BoundedReadWorker -Vendor 'codex' -CliPath $codexCli -ProjectPath $projectRoot -OutputPath $OutputPath -Prompt $prompt -PromptPath $PromptPath -Model $resolvedModel -Effort $Effort -TimeoutMs $TimeoutMs -ReadMaxToolCalls $ReadMaxToolCalls -ReadMaxTurns $ReadMaxTurns -ReadMaxInputTokens $ReadMaxInputTokens -ReadMaxMs $ReadMaxMs -Context $DispatchContext -Resolution $routerPick -SelectionReason $SelectionReason
    if ($Json) { $readResult | ConvertTo-Json -Depth 40 } else { $readResult }
    return
}
$sandbox = if ($Preflight -or $ReadOnly) { 'read-only' } else { 'workspace-write' }
# Builders (not reviews) run with full access on every platform. Windows has no
# Codex sandbox upstream; on POSIX, workspace-write always keeps .git read-only
# (even a directory passed with --add-dir), so a sandboxed builder can neither
# commit nor, by default, reach package indexes. Reviewers keep a real read-only
# sandbox; the tree check is only a defensive backstop.
$builderUnsandboxed = (-not $Preflight) -and (-not $ReadOnly)
$verifyReadOnly = $ReadOnly -and -not $Preflight
. (Join-Path $PSScriptRoot 'readonly-worker-evidence.ps1')
$script:readOnlyWarnings = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
if ($builderUnsandboxed) {
    $sandbox = if ($env:OS -eq 'Windows_NT') { 'danger-full-access (windows: codex sandbox removed upstream)' } else { 'danger-full-access (posix builder: git commits and package indexes)' }
}
$sandboxArgs = if ($builderUnsandboxed) {
    @('-c', 'default_permissions=":danger-full-access"')
} else {
    @(Get-CodexReadOnlySandboxArguments)
}
# Ad hoc workers often write their own report at -OutputPath; capture the final chat
# message separately so it can never overwrite that report.
$lastMessagePath = if ($AdHoc) { "$OutputPath.last-message.tmp" } else { $OutputPath }
$finalMessagePath = "$OutputPath.final.md"
$workerOutputKept = $false
$args = @(
    '--ask-for-approval', 'never',
    'exec',
    '--ignore-user-config'
) + $sandboxArgs + @(
    '--cd', $projectRoot,
    '--model', $resolvedModel,
    '--output-last-message', $lastMessagePath,
    '-'
)

if ($Effort) { $args = @($args[0..($args.Count - 2)]) + @('-c', ('model_reasoning_effort="{0}"' -f $Effort), '-') }
if ($verifyReadOnly) { $args = @($args[0..($args.Count - 2)]) + @('--json', '-') }

$probeStartedAt = [datetimeoffset]::UtcNow
$dispatchStarted = [datetimeoffset](& $script:RouterDiagnosisClock)
$dispatchId = $DispatchContext.dispatch_id
$diagnosis = $null
$dispatchDiagnosis = $null
$backupPick = $null
$unexplainedRetried = $false
$singleDispatchRefused = $null
$dispatchAttempts = [System.Collections.Generic.List[object]]::new()
$workerOrphansStopped = [System.Collections.Generic.List[object]]::new()
$capacityBackoffs = [System.Collections.Generic.List[object]]::new()
$started = Get-Date
$proc = $null
$streamPath = "$OutputPath.stream.log"
$provenancePath = "$OutputPath.provenance.json"
$provenanceWritten = $false
$workerIo = $null
Set-DispatchSignalEvidencePath -Path $provenancePath

if (-not $DispatchContext.requested_model) { $DispatchContext.requested_model = $resolvedModel }
if (-not $temporaryOutput) {
    Write-RouterDispatchEvidence -Path $provenancePath -Record ([pscustomobject]@{resolved_model=$routerPick.model;lane='codex';effort=$Effort;difficulty=$resolvedDifficulty}) -Context $DispatchContext -Phase started
}
$exitCode = $null
$timedOut = $false
$actualModel = $null
$actualUsage = $null

$startCommit = if (-not $Preflight -and -not $ReadOnly) {
    Get-WorkerStartCommit -Tree $projectRoot
} else { $null }

$untrackedBefore = @()
$untrackedCreated = @()
function Get-ProjectUntrackedPaths {
    # NUL delimiters preserve spaces, quotes, Unicode and embedded newlines in paths.
    $statusText = (@(& git -C $projectRoot status --porcelain --untracked-files=all -z) -join "`n")
    if ($LASTEXITCODE -ne 0) { throw 'CODEX_UNTRACKED_STATUS_FAILED: could not inspect project untracked paths.' }
    return @($statusText.Split([char]0) | Where-Object { $_.StartsWith('?? ') } | ForEach-Object { $_.Substring(3) })
}
function Update-AdHocUntrackedPaths {
    if ($AdHoc) {
        $script:untrackedCreated = @(Get-ProjectUntrackedPaths | Where-Object { $_ -cnotin $untrackedBefore })
        if ($script:untrackedCreated.Count) { [Console]::Error.WriteLine('WARNING: ad-hoc worker created untracked paths: ' + ($script:untrackedCreated -join ', ')) }
    }
}
if ($AdHoc) { $untrackedBefore = @(Get-ProjectUntrackedPaths) }
try {
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    . (Join-Path $repoRoot 'scripts/worker-session.ps1')
    Set-WorkerSessionEnvironment -StartInfo $startInfo
    # Coordinator-only bootstrap must never propagate to workers, including direct wrapper calls.
    $startInfo.Environment.Remove('DT_BUILD_LEAN_BOOTSTRAP') | Out-Null
    $cliExtension = [System.IO.Path]::GetExtension($codexCli).ToLowerInvariant()
    $prefixArgs = @()
    if ($cliExtension -in @('.cmd', '.bat')) {
        $startInfo.FileName = $env:ComSpec
        $quotedCli = '"' + $codexCli.Replace('"', '""') + '"'
        $quotedArgs = @($args | ForEach-Object { '"' + ([string]$_).Replace('"', '\"') + '"' })
        $prefixArgs = @('/d', '/s', '/c', ($quotedCli + ' ' + ($quotedArgs -join ' ')))
        $args = @()
    }
    elseif ($cliExtension -eq '.ps1') {
        $startInfo.FileName = 'pwsh'
        $prefixArgs = @(Get-Utf8PowerShellArguments -ScriptPath $codexCli)
    }
    else {
        $startInfo.FileName = $codexCli
    }
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $utf8 = [Text.UTF8Encoding]::new($false)
    $startInfo.StandardInputEncoding = $utf8
    $startInfo.StandardOutputEncoding = $utf8
    $startInfo.StandardErrorEncoding = $utf8
    $startInfo.CreateNoWindow = $true
    $startInfo.WorkingDirectory = $projectRoot
    # Builders write logs to DT_BUILD_LOG_DIR (standing rule): the job folder or the run folder, never the worktree.
    . (Join-Path $PSScriptRoot 'worker-standing-rules.ps1')
    if (-not $Preflight) { $startInfo.Environment['DT_BUILD_LOG_DIR'] = Get-WorkerLogDirectory -ProjectRoot $projectRoot -OutputPath $OutputPath -Label 'codex' }
    foreach ($arg in @($prefixArgs) + @($args)) { [void]$startInfo.ArgumentList.Add($arg) }
    $workerIo = Set-DispatchWorkerFileStdio -StartInfo $startInfo
    $null = Set-WorkerOwnSession -StartInfo $startInfo

    $readOnlyBefore = if ($verifyReadOnly) { Get-ReadOnlyTreeSnapshot -Root $projectRoot -IgnoreDir (Split-Path -Parent $OutputPath) } else { $null }
    :dispatch do {
    $pendingStop = Get-DispatchWorkerStop -ExitCode 0
    if ($pendingStop) {
        throw "CODEX_INVOKE_STOPPED: $($pendingStop.signal). Redacted stream: $streamPath"
    }
    $attemptStarted = [datetimeoffset](& $script:RouterDiagnosisClock)
    $diagnosis = $null
    $dispatchDiagnosis = $null
    if ($proc) { $proc.Dispose() }
    # Never accept a retained message from an earlier failed launch.
    Remove-Item -LiteralPath $OutputPath, $lastMessagePath, $finalMessagePath -Force -ErrorAction SilentlyContinue
    $workerOutputKept = $false
    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $startInfo
    $null = Initialize-WorkerProcessJob
    $frontierLaunch = Start-RouterFrontierDispatch -Resolution $routerPick -DispatchId $dispatchId
    # Prepare the retry prompt before launch: Linux reads a regular file, while
    # Windows retains its asynchronous pipe transport.
    $continuationPreamble = $null
    if (-not $Preflight -and $dispatchAttempts.Count -gt 0) {
        $continuationPreamble = Get-CodexContinuationPreamble -DispatchAttempt ($dispatchAttempts.Count + 1) -Previous $dispatchAttempts[$dispatchAttempts.Count - 1] -StreamLogPath ([IO.Path]::GetFullPath($streamPath))
    }
    $dispatchPrompt = if ($continuationPreamble) { $continuationPreamble + $prompt } else { $prompt }
    if ($workerIo) { Write-DispatchWorkerPrompt -Io $workerIo -Prompt $dispatchPrompt }
    try {
    if (-not $proc.Start()) { throw "CODEX_INVOKE_FAIL: failed to start codex CLI." }
    } catch { Undo-RouterFrontierReservation -Resolution $routerPick -DispatchId $dispatchId; throw }

    # Non-Linux platforms drain both pipes before writing stdin to avoid deadlock.
    $stdoutTask = if (-not $workerIo) { $proc.StandardOutput.ReadToEndAsync() }
    $stderrTask = if (-not $workerIo) { $proc.StandardError.ReadToEndAsync() }
    $stdinTask = if (-not $workerIo) { $proc.StandardInput.WriteAsync($dispatchPrompt) }
    $stdinClosed = [bool]$workerIo
    while (-not $proc.HasExited -and (([datetimeoffset](& $script:RouterDiagnosisClock) - $dispatchStarted).TotalMilliseconds -lt $TimeoutMs)) {
        if (Get-DispatchSignalReceipt) {
            $null = Set-DispatchTerminatedEvidence -Path $provenancePath -Receipt (Get-DispatchSignalReceipt)
            try { $proc.Kill($true) } catch { if (-not $proc.HasExited) { throw } }
            [void]$proc.WaitForExit(5000)
            break
        }
        if (-not $stdinClosed -and $stdinTask.IsCompleted) {
            [void]$stdinTask.GetAwaiter().GetResult()
            $proc.StandardInput.Close()
            $stdinClosed = $true
        }
        Start-Sleep -Milliseconds 20
    }
    $timedOut = -not $proc.HasExited
    if ($timedOut) {
        try { $proc.Kill($true) } catch { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
        [void]$proc.WaitForExit(5000)
    }
    # Linux reads regular files after cleanup; other platforms retain bounded pipe drains.
    if ($workerIo) {
        # Stop owned descendants before reading regular files. No EOF/pipe drain
        # can hold this poll loop hostage after the caller terminal disappears.
        $orphans = @(Stop-WorkerJobProcesses)
        $completion = [pscustomobject]@{
            stdout=[IO.File]::ReadAllText($workerIo.stdout)
            stderr=[IO.File]::ReadAllText($workerIo.stderr)
            orphans_stopped=$orphans
        }
    } else {
        $completion = Complete-WorkerDispatch -OutputTasks @($stdoutTask, $stderrTask)
    }
    $stdout = $completion.stdout
    $stderr = $completion.stderr
    foreach ($orphan in $completion.orphans_stopped) { $workerOrphansStopped.Add($orphan) }
    $exitCode = if ($timedOut) { 124 } else { $proc.ExitCode }
    $workerStop = Get-DispatchWorkerStop -ExitCode $exitCode -TimedOut $timedOut
    $durationMs = [int][Math]::Round(((Get-Date) - $started).TotalMilliseconds)
    $streamText = Invoke-SecretRedaction -Text (($stdout, $stderr) -join "`n")
    # Read-only workers run with --json: stdout is then only CLI frames, and the session
    # id arrives as the thread.started frame instead of a stderr banner.
    $readOnlyEvidence = if ($verifyReadOnly) { Get-ReadOnlyWorkerEvidence -Stream (Invoke-SecretRedaction -Text $stdout) } else { $null }
    $sessionId = if ($readOnlyEvidence) { $readOnlyEvidence.thread_id } else { $null }
    $executionEvidence = Read-RouterCodexExecutionEvidence -StartedAt $started -Stream $stderr -Project $projectRoot -SessionId $sessionId
    $actualModel = $executionEvidence.model
    $actualUsage = $executionEvidence.usage

    if ($dispatchAttempts.Count -eq 0) { [System.IO.File]::WriteAllText($streamPath, $streamText) }
    else { [System.IO.File]::AppendAllText($streamPath, "`n--- dispatch attempt $($dispatchAttempts.Count + 1) ---`n" + $streamText) }
    $attemptRecord = [pscustomobject]@{
        dispatch_attempt = $dispatchAttempts.Count + 1
        started_at_utc = $attemptStarted.ToUniversalTime().ToString('o')
        duration_ms = [long](([datetimeoffset](& $script:RouterDiagnosisClock)) - $attemptStarted).TotalMilliseconds
        exit_code = $exitCode; timed_out = $timedOut
        model = $resolvedModel; effort = $Effort; failure_category = $null; failure_detail = $null
        continuation_preamble = [bool]$continuationPreamble
    }
    $dispatchAttempts.Add($attemptRecord)

    if ($AdHoc -and (Test-Path -LiteralPath $lastMessagePath)) {
        if (Test-Path -LiteralPath $OutputPath) {
            # The worker wrote -OutputPath itself (it was removed before launch): keep its
            # report and file the final chat message beside it.
            Move-Item -LiteralPath $lastMessagePath -Destination $finalMessagePath -Force
            $workerOutputKept = $true
            $workerReport = Get-Content -Raw -LiteralPath $OutputPath
            if (-not [string]::IsNullOrEmpty($workerReport)) { [System.IO.File]::WriteAllText($OutputPath, (Invoke-SecretRedaction -Text $workerReport)) }
        }
        else { Move-Item -LiteralPath $lastMessagePath -Destination $OutputPath -Force }
    }
    $messageFile = if ($workerOutputKept) { $finalMessagePath } else { $OutputPath }
    $lastMessage = if (Test-Path -LiteralPath $messageFile) {
        Get-Content -Raw -LiteralPath $messageFile
    }
    else { "" }

    # The retained final message is evidence too: redact it before hashing or
    # writing provenance, not only the process stream.
    if (-not [string]::IsNullOrEmpty($lastMessage)) {
        $lastMessage = Invoke-SecretRedaction -Text $lastMessage
        [System.IO.File]::WriteAllText($messageFile, $lastMessage)
    }

    $failureReason = ''
    $failureCategory = $null
    $failureDetail = $null
    $blockedReportDetail = Get-CodexBlockedReportDetail -Text $lastMessage
    $shapeErrors = @()
    $reportVersionWarning = $null
    $readOnlyChanged = if ($verifyReadOnly) {
        @(Get-ReadOnlyTreeChanges -Before $readOnlyBefore -After (Get-ReadOnlyTreeSnapshot -Root $projectRoot -IgnoreDir (Split-Path -Parent $OutputPath)))
    } else { @() }
    if ($workerStop) {
        $failureReason = "CODEX_INVOKE_STOPPED: $($workerStop.signal). Redacted stream: $streamPath"
        $failureCategory = 'stopped'
    }
    elseif ($timedOut) {
        $failureReason = "CODEX_INVOKE_TIMEOUT: codex exec exceeded ${TimeoutMs}ms and its process tree was terminated. Redacted stream: $streamPath"
        $failureCategory = 'tooling'
    }
    elseif ($blockedReportDetail) {
        $failureDetail = $blockedReportDetail
        $failureReason = "CODEX_REVIEW_BLOCKED: ${failureDetail}. The reviewer could not inspect required inputs. Redacted output: $OutputPath"
        $failureCategory = 'environment'
    }
    elseif ($exitCode -ne 0) {
        $failureReason = "CODEX_INVOKE_FAIL: codex exec exited $exitCode. Redacted stream: $streamPath"
        $failureCategory = 'tooling'
    }

    elseif ($verifyReadOnly -and $executionEvidence.sandbox -in @('danger-full-access','workspace-write')) {
        # The CLI's own rollout records the policy it applied; never accept a reader it ran writable.
        $failureReason = "CODEX_READONLY_SANDBOX_MISMATCH: the CLI recorded sandbox '$($executionEvidence.sandbox)' for a read-only worker. Its report is rejected. Rollout: $($executionEvidence.rollout_path)"
        $failureCategory = 'environment'
    }
    elseif ($verifyReadOnly -and $readOnlyEvidence.writes.Count -gt 0) {
        $failureReason = "CODEX_READONLY_VIOLATION: worker mutation evidence: $($readOnlyEvidence.writes -join '; '). Its report is rejected. Redacted stream: $streamPath"
        $failureCategory = 'model-output'
    }
    elseif ($verifyReadOnly -and -not $readOnlyEvidence.complete) {
        $failureReason = "CODEX_READONLY_EVIDENCE_INCOMPLETE: the CLI's structured event stream is malformed, unfinished, failed or names an unsupported tool. Its report is rejected. Redacted stream: $streamPath"
        $failureCategory = 'model-output'
    }
    elseif ([string]::IsNullOrWhiteSpace($lastMessage)) {
        $failureReason = "CODEX_INVOKE_FAIL: codex exec returned no final message. Redacted stream: $streamPath"
        $failureCategory = 'model-output'
    }
    elseif ($Preflight -and $lastMessage.Trim() -ne 'OK') {
        $failureReason = "CODEX_PREFLIGHT_FAIL: expected OK, received '$($lastMessage.Trim())'. Redacted stream: $streamPath"
        $failureCategory = 'model-output'
    }
    elseif (-not $Preflight -and -not $Scrutiny -and -not $AdHoc) {
        $shape = Get-ReportShapeResult -Text $lastMessage -RunId $promptRunId -ChunkId $promptChunkId -ExpectedAttempt $Attempt
        $shapeErrors = @($shape.errors)
        $reportVersionWarning = $shape.warning
        if ($shapeErrors.Count -gt 0) {
            $failureReason = "CODEX_OUTPUT_INVALID: $($shapeErrors -join '; '). Redacted output: $OutputPath"
            $failureCategory = 'model-output'
        }
    }
    if (-not $failureReason -and -not $Preflight -and $exitCode -eq 0) {
        # Exit 0 with a closing question is a stop, not a success; it is never retried.
        $needsInputQuestion = Get-CodexNeedsInputQuestion -Text $lastMessage
        if ($needsInputQuestion) {
            $failureCategory = 'needs_input'
            $failureDetail = $needsInputQuestion
            $failureReason = "CODEX_NEEDS_INPUT: the worker exited 0 but stopped to ask instead of finishing: $needsInputQuestion Redacted output: $OutputPath"
        }
    }

    $limitBlock = $null
    if (-not $workerStop -and -not $timedOut -and $exitCode -ne 0 -and -not $blockedReportDetail) {
        # Without --json, codex exec writes progress and errors to stderr and only the final agent
        # message to stdout, so stdout is model text and never a source of error events. Read-only
        # workers run with --json, where the CLI reports errors only as structured stdout frames:
        # add those trusted error/turn.failed messages (never item text) ahead of stderr.
        $codexErrorText = if ($readOnlyEvidence) { (@((Get-ReadOnlyCliErrorText $readOnlyEvidence), $stderr) | Where-Object { $_ }) -join "`n" } else { $stderr }
        $refusal = Test-RouterLimitRefusal -Vendor codex -Text $codexErrorText
        $tooLarge = Test-RouterInputTooLarge -Vendor codex -Text $codexErrorText
        $capacitySignal = Get-CodexCapacitySignal -ErrorText $codexErrorText
        if ($tooLarge.too_large) {
            # The caller's prompt is over Codex's input cap: no vendor diagnosis, no retry, and the alert names the sizes.
            $failureReason = "CODEX_INPUT_TOO_LARGE: prompt is $($tooLarge.actual_chars) characters; Codex accepts at most $($tooLarge.max_chars). Split the prompt. Redacted stream: $streamPath"
            $failureCategory = 'tooling'
            $key = 'input-too-large:codex:' + $dispatchId + ':' + $tooLarge.actual_chars + ':' + $tooLarge.max_chars
            $message = Get-RouterAlertMessage -Key $key -Model $resolvedModel -Category $Category -ArtifactPath $provenancePath
            $null = Send-RouterAlert -Key $key -Message $message -ChatToStderr:$Json
        }
        elseif ($refusal.refused) {
            $blockArgs = @{ Vendor='codex'; Reason='usage-limit refusal from codex exec' }
            if ($refusal.reset_at_utc) { $blockArgs.ResetAtUtc = [datetimeoffset]$refusal.reset_at_utc }
            $limitBlock = Add-RouterVendorBlock @blockArgs
            $quotaUsage = Get-RouterCodexUsage
            $quotaPercent = Format-RouterUsageText -Usage $quotaUsage
            if (-not $quotaPercent) { $quotaPercent = 'unknown% used / unknown% left' }
            $failureReason = "ROUTER_LIMIT: codex at its usage limit ($quotaPercent); $(Format-RouterResumeAfterEt -AtUtc ([datetimeoffset]$limitBlock.reset_at_utc) -Source $limitBlock.resume_after_source)"
            $failureCategory = 'environment'
            $failureDetail = 'quota'
        }
        elseif ($capacitySignal) {
            $failureCategory = 'capacity'
            $failureDetail = Invoke-SecretRedaction -Text $capacitySignal
            $attemptRecord.failure_category = 'capacity'
            $attemptRecord.failure_detail = $failureDetail
            # A refusal can follow substantial work. Discard its partial final message;
            # each retry starts a fresh exec with the same prompt, argv and output path.
            Remove-Item -LiteralPath $OutputPath, $lastMessagePath, $finalMessagePath -Force -ErrorAction SilentlyContinue
            if ($SingleDispatch) {
                $singleDispatchRefused = 'capacity'
                $failureCategory = 'single-dispatch-refused'
                $failureReason = "CODEX_SINGLE_DISPATCH_REFUSED: capacity: $failureDetail; -SingleDispatch launches exactly one child, so no capacity backoff or second dispatch was attempted. Redacted stream: $streamPath"
            }
            elseif ($capacityBackoffs.Count -lt $CapacityBackoffMs.Count) {
                $waitMs = $CapacityBackoffMs[$capacityBackoffs.Count]
                $waitStarted = [datetimeoffset](& $script:RouterDiagnosisClock)
                $etZone = [TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time')
                $waitEt = [TimeZoneInfo]::ConvertTime($waitStarted, $etZone).ToString('yyyy-MM-dd HH:mm:ss.fff') + ' ET'
                $resumeEt = [TimeZoneInfo]::ConvertTime($waitStarted.AddMilliseconds($waitMs), $etZone).ToString('yyyy-MM-dd HH:mm:ss.fff') + ' ET'
                $waitMessage = "CODEX_CAPACITY_WAIT: $failureDetail; wait ${waitMs}ms from $waitEt until $resumeEt; retry $($capacityBackoffs.Count + 1)/$($CapacityBackoffMs.Count), same model $resolvedModel and effort $Effort."
                $capacityBackoffs.Add([pscustomobject]@{ after_dispatch_attempt = $dispatchAttempts.Count; wait_ms = $waitMs; wait_started_et = $waitEt; resume_after_et = $resumeEt; failure_detail = $failureDetail; message = $waitMessage })
                [Console]::Error.WriteLine($waitMessage)
                [System.IO.File]::AppendAllText($streamPath, "`n$waitMessage`n")
                # Persist before sleeping so an interrupted wait still has capacity evidence.
                if (-not $temporaryOutput) {
                    $waiting = [ordered]@{
                        approval_operation = $ApprovalOperation
                        pass = $false; lane = 'codex'; vendor = 'codex'; tier = $Tier; category = $Category
                        attempt = $Attempt; resolved_model = $resolvedModel; effort = $Effort
                        failure_category = 'capacity'; failure_detail = $failureDetail; diagnosis = $null
                        output_path = $null; stream_log_path = $streamPath; termination_reason = $waitMessage
                        dispatched_at_utc = $started.ToUniversalTime().ToString('o')
                        dispatch_attempts = @($dispatchAttempts.ToArray()); capacity_backoffs = @($capacityBackoffs.ToArray())
                    }
                    [IO.File]::WriteAllText($provenancePath, ($waiting | ConvertTo-Json -Depth 8))
                }
                & $script:RouterDispatchSleep $waitMs
                # Capacity wait and earlier work must not consume the fresh attempt's timeout.
                $dispatchStarted = [datetimeoffset](& $script:RouterDiagnosisClock)
                continue dispatch
            }
            else {
                $totalWaitMs = [long]0
                foreach ($backoff in $capacityBackoffs) { $totalWaitMs += $backoff.wait_ms }
                $failureReason = "CODEX_CAPACITY_EXHAUSTED: $failureDetail; vendor capacity unavailable after $($dispatchAttempts.Count) dispatch attempts and ${totalWaitMs}ms of bounded backoff. Same model $resolvedModel and effort $Effort retained. Redacted stream: $streamPath"
            }
        }
        else {
            $dispatchDiagnosis = Resolve-RouterDispatchFailure -Vendor codex -ErrorText $codexErrorText
            if (Get-DispatchSignalReceipt) { continue dispatch }
            $diagnosis = $dispatchDiagnosis.verdict
            $failureCategory = 'environment'
            $attemptRecord.failure_category = $failureCategory
            # Only nonterminal events need a wrapper row; terminal events come from provenance.
            $appendEvent = {
                $row = [ordered]@{
                    key = ($dispatchId + ':' + [guid]::NewGuid().ToString('N')); at = ([datetimeoffset](& $script:RouterDiagnosisClock)).ToUniversalTime().ToString('o')
                    run_id = $(if ($Preflight) { 'preflight' } else { $promptRunId }); repo = $outcomeRepo
                    lane = 'codex'; model = $resolvedModel; category = $Category; attempt = $Attempt
                    pass = $false; escalated = $false; failure_category = 'environment'; diagnosis = $diagnosis; source = 'dt-build'; tier = $Tier
                }
                $row.source = 'dispatch-event'
                Add-RouterOutcomeBestEffort -Row $row
            }
            if ($SingleDispatch -and $diagnosis -in @('offline', 'unexplained')) {
                # Both branches would relaunch the child; single-dispatch fails closed instead.
                $singleDispatchRefused = $diagnosis
                $failureCategory = 'single-dispatch-refused'
                $failureReason = "CODEX_SINGLE_DISPATCH_REFUSED: ${diagnosis}: -SingleDispatch launches exactly one child, so no recovery wait or second dispatch was attempted. Redacted stream: $streamPath"
            }
            else { switch ($diagnosis) {
                'offline' {
                    $outageStart = [datetimeoffset](& $script:RouterDiagnosisClock)
                    do {
                        $remaining = $TimeoutMs - (([datetimeoffset](& $script:RouterDiagnosisClock)) - $dispatchStarted).TotalMilliseconds
                        if ($remaining -le 0) { break }
                        & $script:RouterDispatchSleep ([int][Math]::Min(60000, $remaining))
                        if (Get-DispatchSignalReceipt) { continue dispatch }
                        if ((([datetimeoffset](& $script:RouterDiagnosisClock)) - $dispatchStarted).TotalMilliseconds -ge $TimeoutMs) { break }
                        $dispatchDiagnosis = Resolve-RouterDispatchFailure -Vendor codex -ErrorText ''
                        if (Get-DispatchSignalReceipt) { continue dispatch }
                    } while ($dispatchDiagnosis.verdict -eq 'offline')
                    if ($dispatchDiagnosis.verdict -ne 'offline' -and (([datetimeoffset](& $script:RouterDiagnosisClock)) - $dispatchStarted).TotalMilliseconds -lt $TimeoutMs) {
                        if ((([datetimeoffset](& $script:RouterDiagnosisClock)) - $outageStart).TotalMinutes -gt 5) {
                            $etZone = [TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time')
                            $key = 'router-offline:' + [TimeZoneInfo]::ConvertTime($outageStart, $etZone).ToString('yyyy-MM-dd HH:mm') + ' ET'
                            $null = Send-RouterAlert -Key $key -Message (Get-RouterAlertMessage -Key $key) -ChatToStderr:$Json
                        }
                        & $appendEvent
                        if ($dispatchDiagnosis.verdict -eq 'vendor_incident') {
                            $diagnosis = 'vendor_incident'
                            $backupPick = Resolve-RouterModel -Category $Category -Lane claude -Protected:$isProtected @routingDifficultyArgs -SkipModelCheck -SendAlerts -ChatToStderr:$Json
                            $failureReason = 'ROUTER_VENDOR_INCIDENT'
                            break
                        }
                        continue dispatch
                    }
                    $failureReason = 'ROUTER_OFFLINE'
                }
                'vendor_incident' {
                    $backupPick = Resolve-RouterModel -Category $Category -Lane claude -Protected:$isProtected @routingDifficultyArgs -SkipModelCheck -SendAlerts -ChatToStderr:$Json
                    $failureReason = 'ROUTER_VENDOR_INCIDENT'
                }
                'unexplained' {
                    if (-not $unexplainedRetried) { & $appendEvent; $unexplainedRetried = $true; continue dispatch }
                    $failureReason = 'ROUTER_UNEXPLAINED'
                    $key = 'vendor-error:codex:' + $dispatchId
                    $message = Get-RouterAlertMessage -Key $key -Model $resolvedModel -Category $Category -ErrorText $codexErrorText -Checks $dispatchDiagnosis.checks -ArtifactPath $provenancePath -PromptText $prompt -InvocationText ($startInfo.ArgumentList -join ' ')
                    $null = Send-RouterAlert -Key $key -Message $message -Vendor codex -ErrorText $codexErrorText -Probe:$Preflight -ChatToStderr:$Json
                }
            } }
        }
    }

    $attemptRecord.failure_category = $failureCategory
    $attemptRecord.failure_detail = $failureDetail
    break
    } while ($true)
    if ($failureReason -in @('ROUTER_OFFLINE','ROUTER_VENDOR_INCIDENT','ROUTER_UNEXPLAINED')) {
        $failureCategory = 'environment'
    } else {
        $diagnosis = $null
        $dispatchDiagnosis = $null
    }

    $cliVersion = if ([System.IO.Path]::GetExtension($codexCli).ToLowerInvariant() -eq '.ps1') {
        ($null | & pwsh -NoProfile -File $codexCli --version 2>&1) -join ' '
    } else { ($null | & $codexCli --version 2>&1) -join ' ' }
    $codexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
    $cachePath = Join-Path $codexHome 'models_cache.json'
    $cacheFetchedAt = $null
    if (Test-Path -LiteralPath $cachePath) {
        try { $cacheFetchedAt = (Get-Content -Raw -LiteralPath $cachePath | ConvertFrom-Json).fetched_at } catch { }
    }
    $authSurface = 'unknown'
    $authPath = Join-Path $codexHome 'auth.json'
    if (Test-Path -LiteralPath $authPath) {
        try {
            $auth = Get-Content -Raw -LiteralPath $authPath | ConvertFrom-Json
            if ($auth.PSObject.Properties.Name -contains 'auth_mode') { $authSurface = [string]$auth.auth_mode }
        } catch { }
    }
    $forcedLoginMethod = $null
    $configPath = Join-Path $codexHome 'config.toml'
    if (Test-Path -LiteralPath $configPath) {
        $authMatch = [regex]::Match((Get-Content -Raw -LiteralPath $configPath), '(?m)^forced_login_method\s*=\s*"([^"]+)"')
        if ($authMatch.Success) { $forcedLoginMethod = $authMatch.Groups[1].Value }
    }

    Update-AdHocUntrackedPaths
    $changedFileCheck = if ($startCommit) { Get-WorkerChangedFiles -Tree $projectRoot -StartCommit $startCommit -ReportPath $OutputPath } else { $null }
    $result = [pscustomobject]@{
        approval_operation = $ApprovalOperation
        start_commit = $startCommit
        write_mode = [bool](-not $ReadOnly -and -not $Preflight)
        actual_changed_files = @(if ($changedFileCheck) { $changedFileCheck.actual_changed_files })
        warnings = @(if ($changedFileCheck) { $changedFileCheck.warnings }; $script:readOnlyWarnings | Sort-Object)
        readonly_worker_evidence = $readOnlyEvidence
        readonly_workspace_delta = [pscustomobject]@{
            detected = @($readOnlyChanged).Count -gt 0
            samples = @($readOnlyChanged | Where-Object { $_ -notlike 'diff:*' } | Select-Object -First 5)
        }
        rollout_path           = $executionEvidence.rollout_path
        untracked_created      = @($untrackedCreated)
        pass                   = [string]::IsNullOrWhiteSpace($failureReason)
        lane                   = 'codex'
        preflight              = [bool]$Preflight
        tier                   = $Tier
        workstation = $workstation
        dispatched_at_utc = $started.ToUniversalTime().ToString('o')
        difficulty             = $resolvedDifficulty
        difficulty_reason      = $(if ($resolvedDifficulty) { $DifficultyReason } else { $null })
        retry_at_hard_from     = $RetryAtHardFrom
        category               = $Category
        protected              = $isProtected
        escalated_from         = $escalatedFrom
        router_reason          = $routerReason
        router_table_source    = $routerPick.table_source
        router_table_date      = $routerPick.table_date
        job                    = $routerPick.job
        vendor                 = $routerPick.vendor
        requested_model        = $preferred
        resolved_model         = $routerPick.model
        model_ladder           = $modelLadder
        selection_reason       = if ($Preflight) { $null } else { $SelectionReason }
        disclosure_line        = $disclosureLine
        effort                 = $Effort
        reasoning_effort       = $Effort
        attempt                = $Attempt
        sandbox                = $sandbox
        windows_sandbox        = if (($Preflight -or $ReadOnly) -and $env:OS -eq 'Windows_NT') { 'mxc' } else { $null }
        # Approval policy and sandbox mode are separate controls: the global
        # --ask-for-approval never pin makes non-interactive behavior part of
        # the wrapper contract instead of an inherited default.
        approval_mode          = 'never'
        codex_cli_version      = $cliVersion
        auth_surface           = $authSurface
        forced_login_method    = $forcedLoginMethod
        model_cache_fetched_at = $cacheFetchedAt
        duration_ms            = $durationMs
        timeout_ms             = $TimeoutMs
        prompt_sha256          = $promptSha256
        dispatched_prompt_sha256 = $dispatchedPromptSha256
        output_sha256          = if (Test-Path -LiteralPath $OutputPath) { (Get-FileHash -LiteralPath $OutputPath -Algorithm SHA256).Hash.ToLowerInvariant() } else { $null }
        output_path            = if ($temporaryOutput -or -not (Test-Path -LiteralPath $OutputPath)) { $null } else { (Resolve-Path -LiteralPath $OutputPath).Path }
        stream_log_path        = if ($temporaryOutput -or -not (Test-Path -LiteralPath $streamPath)) { $null } else { (Resolve-Path -LiteralPath $streamPath).Path }
        worker_output_kept     = $workerOutputKept
        final_message_path     = if ($workerOutputKept -and (Test-Path -LiteralPath $finalMessagePath)) { (Resolve-Path -LiteralPath $finalMessagePath).Path } else { $null }
        failure_category       = $failureCategory
        failure_detail         = $failureDetail
        dispatch_attempts      = @($dispatchAttempts.ToArray())
        capacity_backoffs      = @($capacityBackoffs.ToArray())
        single_dispatch        = [bool]$SingleDispatch
        process_custody        = $script:WorkerJobState
        orphans_stopped        = @($workerOrphansStopped.ToArray())
        single_dispatch_refused_branch = $singleDispatchRefused
        diagnosis              = $diagnosis
        dispatch_diagnosis     = $dispatchDiagnosis
        backup_pick            = $backupPick
        dispatch_id            = $dispatchId
        vendor_block           = $limitBlock
        termination_reason     = $failureReason
        output_shape_errors    = @($shapeErrors)
        report_version_warning = $reportVersionWarning
    }

    if ($Preflight -and $result.pass) {
        try { Complete-RouterProbeRecovery -Vendor codex -StartedAt $probeStartedAt }
        catch { [Console]::Error.WriteLine('ROUTER_ALERT_RECOVERY_FAILED: codex') }
    }
    if ($Preflight -and -not $result.pass) {
        Add-RouterPreflightOutcome -DispatchId $dispatchId -Repo $outcomeRepo -Tier $Tier -Lane 'codex' -Model $resolvedModel -Category $Category -Attempt $Attempt -FailureCategory $failureCategory -Diagnosis $diagnosis
    }
    Set-DispatchWorkerStopFields -Record $result -Stop $workerStop
    if (-not $temporaryOutput) {
        Write-RouterDispatchEvidence -Path $provenancePath -Record $result -Context $DispatchContext -ExitCode $exitCode -ActualModel $actualModel -Usage $actualUsage
        $provenanceWritten = $true
        $result | Add-Member -NotePropertyName provenance_path -NotePropertyValue ([IO.Path]::GetFullPath($provenancePath))
    }

    if (-not $result.pass -and $diagnosis) {
        if ($Json) { $result | ConvertTo-Json -Depth 8 } else { $result }
        exit 1
    }
    if (-not $result.pass) { throw $failureReason }
    if ($Json) { $result | ConvertTo-Json -Depth 5 }
    else { $result }
}
catch {
    if (-not $temporaryOutput -and -not $provenanceWritten) {
        Update-AdHocUntrackedPaths
        $durationMs = [int][Math]::Round(((Get-Date) - $started).TotalMilliseconds)
        $fallback = [pscustomobject]@{
            approval_operation = $ApprovalOperation; attempt = $Attempt
            untracked_created = @($untrackedCreated)
            pass = $false; preflight = [bool]$Preflight; tier = $Tier; effort = $Effort; reasoning_effort = $Effort
            workstation = $workstation; dispatched_at_utc = [datetimeoffset]::UtcNow.ToString('o'); difficulty = $resolvedDifficulty; difficulty_reason = $(if ($resolvedDifficulty) { $DifficultyReason } else { $null }); retry_at_hard_from = $RetryAtHardFrom
            category = $Category; protected = $isProtected; escalated_from = $escalatedFrom
            router_reason = $routerReason; router_table_source = $routerPick.table_source; router_table_date = $routerPick.table_date
            job = $routerPick.job; vendor = $routerPick.vendor
            requested_model = $preferred; resolved_model = $routerPick.model
            selection_reason = if ($Preflight) { $null } else { $SelectionReason }
            disclosure_line = $disclosureLine
            sandbox = $sandbox
            approval_mode = 'never'
            duration_ms = $durationMs; timeout_ms = $TimeoutMs; prompt_sha256 = $promptSha256
            output_path = $OutputPath; stream_log_path = if (Test-Path -LiteralPath $streamPath) { $streamPath } else { $null }
            failure_category = 'tooling'; termination_reason = (Invoke-SecretRedaction -Text $_.Exception.Message)
            dispatch_attempts = @($dispatchAttempts.ToArray()); capacity_backoffs = @($capacityBackoffs.ToArray())
            single_dispatch = [bool]$SingleDispatch; single_dispatch_refused_branch = $singleDispatchRefused
            process_custody = $script:WorkerJobState; orphans_stopped = @($workerOrphansStopped.ToArray())
        }
        # A signal can break stdin or pipe collection before the normal exit-code read.
        if ($proc -and $proc.HasExited -and -not $timedOut) { $exitCode = $proc.ExitCode }
        $pendingStop = Get-DispatchWorkerStop -ExitCode $(if ($null -eq $exitCode) { 0 } else { $exitCode }) -TimedOut $timedOut
        if ($pendingStop) {
            if ($pendingStop.execution_result -eq 'terminated') { $exitCode = 143 }
            $fallback.failure_category = 'stopped'
            Set-DispatchWorkerStopFields -Record $fallback -Stop $pendingStop
            foreach ($field in @('diagnosis','dispatch_diagnosis','backup_pick')) { $fallback | Add-Member -Force -NotePropertyName $field -NotePropertyValue $null }
        }
        Write-RouterDispatchEvidence -Path $provenancePath -Record $fallback -Context $DispatchContext -ExitCode $exitCode
    }
    throw
}
finally {
    if (Get-DispatchSignalReceipt) {
        if ($proc -and -not $proc.HasExited) {
            try { $proc.Kill($true); [void]$proc.WaitForExit(5000) } catch { }
        }
        $null = Set-DispatchTerminatedEvidence -Path $provenancePath -Receipt (Get-DispatchSignalReceipt)
    }
    if ($workerIo) { Remove-Item -LiteralPath $workerIo.folder -Recurse -Force -ErrorAction SilentlyContinue }
    if ($proc) { $proc.Dispose() }
    if ($temporaryOutput) {
        Remove-Item -LiteralPath $OutputPath, "$OutputPath.stream.log" -Force -ErrorAction SilentlyContinue
    }
    if ($AdHoc -and $lastMessagePath) { Remove-Item -LiteralPath $lastMessagePath -Force -ErrorAction SilentlyContinue }
}
