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
    [switch]$Preflight,
    [switch]$ReadOnly,
    [switch]$ReadExtract,
    [ValidateRange(1,128)][int]$ReadMaxToolCalls = 24,
    [ValidateRange(1,64)][int]$ReadMaxTurns = 16,
    [ValidateRange(256,1000000)][int]$ReadMaxInputTokens = 750000,
    [ValidateRange(100,540000)][int]$ReadMaxMs = 300000,
    [switch]$Scrutiny,
    [switch]$AdHoc,
    [ValidateRange(1, 2147483647)][int]$MaxFixRounds = 2,
    # Launch the child exactly once. An offline-recovery or unexplained-failure retry would relaunch it;
    # with this switch each fails closed instead (failure_category single-dispatch-refused).
    [switch]$SingleDispatch,
    [string]$ClaudeCliPath = "",
    [object]$DispatchContext,
    [object]$RouterResolution,
    [string]$LogicalTaskId,
    [string]$PriorDispatchId,
    # With -Json, stdout is exactly one JSON document; ROUTER_ALERT pages and diagnostics go to stderr.
    # Capture them apart (1>result.json 2>stderr.log); never merge with 2>&1 before parsing.
    [switch]$Json
)

# invoke-claude-chunk.ps1
# -----------------------
# Claude-lane wrapper for every dt-build Claude chunk, and the Claude adapter under
# scripts/model-router/dispatch.ps1.
#
# The model comes from the shared model router (scripts/model-router/resolve-model.ps1,
# Claude lane) for the chunk's category; -Tier alone maps to a category the same way
# as the Codex wrapper. -Model is an explicit override only.
# The claude CLI accepts --effort; the caller passes the resolved roster effort
# explicitly and provenance records it alongside the model version.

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
. (Join-Path $repoRoot 'scripts/claude-headless-auth.ps1')
$routerPick = $null
trap { $failureRecord = $_; if (Get-Command Exit-RouterFrontierFailure -ErrorAction SilentlyContinue) { Exit-RouterFrontierFailure -FailureRecord $failureRecord }; throw $failureRecord }
$DispatchContext = New-RouterDispatchContext -Context $DispatchContext -PromptPath $PromptPath -AdHoc:$AdHoc -Preflight:$Preflight -Project $ProjectPath -Category $Category -Attempt $Attempt -LogicalTaskId $LogicalTaskId -PriorDispatchId $PriorDispatchId -RequestedModel $Model -OverrideReason $(if ($Model) { $SelectionReason }) -ByNameQuote $(if ($ByNameRequest) { Get-RouterByNameQuote -Model $Model -SelectionReason $SelectionReason })

# Report shape (v3, with v2 accepted and flagged) is shared with the other wrapper.
. (Join-Path $PSScriptRoot 'report-contract.ps1')
. (Join-Path $PSScriptRoot 'worker-process-tree.ps1')

function Get-ClaudeCliPath {
    if (-not [string]::IsNullOrWhiteSpace($ClaudeCliPath)) {
        if (-not (Test-Path -LiteralPath $ClaudeCliPath)) {
            throw "CLAUDE_INVOKE_FAIL: claude CLI override not found: $ClaudeCliPath"
        }
        return (Resolve-Path -LiteralPath $ClaudeCliPath).Path
    }
    $candidates = Get-Command claude.ps1, claude.cmd, claude, claude.exe -ErrorAction SilentlyContinue
    foreach ($cmd in $candidates) {
        if ($cmd -and $cmd.CommandType -in @('Application', 'ExternalScript')) {
            return $cmd.Source
        }
    }
    throw "CLAUDE_INVOKE_FAIL: unable to locate claude CLI executable."
}

if ($env:DT_ROUTER_TEST_FAKE_CLI_ROOT) { Assert-RouterTestCliPath -Path (Get-ClaudeCliPath) }

if (-not (Test-Path -LiteralPath $ProjectPath -PathType Container)) {
    throw "CLAUDE_INVOKE_FAIL: project path not found: $ProjectPath"
}
$projectRoot = (Resolve-Path -LiteralPath $ProjectPath).Path
# Outcome rows name the canonical repo (the main checkout's folder), also when building in a linked worktree.
$outcomeRepo = Split-Path -Leaf $projectRoot
$commonGitDir = @(& git -C $projectRoot rev-parse --path-format=absolute --git-common-dir 2>$null)
if ($LASTEXITCODE -eq 0 -and $commonGitDir.Count -and $commonGitDir[0]) { $outcomeRepo = Split-Path -Leaf (Split-Path -Parent ([string]$commonGitDir[0]).Trim()) }
$gitProbe = & git -C $projectRoot rev-parse --show-toplevel 2>&1
if ($LASTEXITCODE -ne 0) {
    throw "CLAUDE_INVOKE_FAIL: project path is not a git repo: $projectRoot`n$($gitProbe -join "`n")"
}

if (-not $Preflight -and -not $Effort) {
    [Console]::Error.WriteLine('CLAUDE_INVOKE_FAIL: substantive invocation requires -Effort.')
    exit 1
}

# A fresh milestone worktree has no node_modules or venv: install them from its lockfiles before the worker runs.
if (-not $Preflight -and -not $AdHoc) {
    $depsRaw = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'prepare-worktree-deps.ps1') -ProjectPath $projectRoot -Json 2>&1
    if ($LASTEXITCODE -ne 0) {
        [Console]::Error.WriteLine('CLAUDE_INVOKE_FAIL: DEPS_INSTALL_FAIL (environment; consumes no attempt): ' + ($depsRaw -join "`n"))
        exit 1
    }
}

$runPinVendor = $env:DT_BUILD_RUN_PIN_VENDOR
$runPinModel = $env:DT_BUILD_RUN_PIN_MODEL
$runPinActive = -not [string]::IsNullOrWhiteSpace($runPinVendor)
if ($runPinActive) {
    $pinFailure = if ($runPinVendor -ine 'claude') {
        'CLAUDE_INVOKE_FAIL: RUN_PIN_VENDOR: run is pinned to ' + $runPinVendor + ' (' + $runPinModel + '); claude wrapper refused.'
    } elseif (-not [string]::IsNullOrWhiteSpace($Model) -and $Model -cne $runPinModel) {
        'CLAUDE_INVOKE_FAIL: RUN_PIN_MODEL: run is pinned to ' + $runPinModel + '; explicit model ' + $Model + ' refused.'
    } elseif ([string]::IsNullOrWhiteSpace($runPinModel)) {
        'CLAUDE_INVOKE_FAIL: RUN_PIN_MODEL: run pin model is missing.'
    } else { $null }
    if ($pinFailure) {
        if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
            $pinProvenance = [ordered]@{
                approval_operation = $ApprovalOperation; attempt = $Attempt
                pass = $false; preflight = [bool]$Preflight; lane = 'claude'; vendor = 'claude'; tier = $Tier; effort = $Effort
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
    $SelectionReason = if ([string]::IsNullOrWhiteSpace($SelectionReason)) { 'run pin' } else { $SelectionReason + '; run pin ' + $runPinModel }
}

if (-not $Preflight) {
    if ([string]::IsNullOrWhiteSpace($PromptPath) -or -not (Test-Path -LiteralPath $PromptPath -PathType Leaf)) {
        throw "CLAUDE_INVOKE_FAIL: substantive invocation requires an existing -PromptPath."
    }
    if ([string]::IsNullOrWhiteSpace($OutputPath)) {
        throw "CLAUDE_INVOKE_FAIL: substantive invocation requires -OutputPath."
    }
    $PromptPath = (Resolve-Path -LiteralPath $PromptPath).Path
    $OutputPath = [System.IO.Path]::GetFullPath($OutputPath)
    $promptText = Get-Content -Raw -LiteralPath $PromptPath
    . (Join-Path $repoRoot 'scripts/worker-session.ps1')
    $promptText += "`n$(Get-WorkerSessionRule)`n"
    if (-not $AdHoc) {
        . (Join-Path $PSScriptRoot 'worker-attempt-prompt.ps1')
        try { $promptText = Get-WorkerAttemptPrompt -Text $promptText -Attempt $Attempt }
        catch { throw "CLAUDE_INVOKE_FAIL: $($_.Exception.Message)" }
    }
    if ($AdHoc) {
        . (Join-Path $PSScriptRoot 'worker-standing-rules.ps1')
        $hardwareRule = Get-WorkerHardwareRule
        $repairRule = if (-not $ReadOnly -and -not $ReadExtract) { Get-WorkerFixRoundRule -MaxFixRounds $MaxFixRounds }
        if (-not $ReadExtract) { $promptText += "`nStanding execution rules:`n- $hardwareRule`n$(if ($repairRule) { "- $repairRule`n" })- $(Get-WorkerEnvironmentRule -ReadOnly:$ReadOnly)`n" }
    }
    # Pasted sources, evidence packets and histories have pushed review prompts past Codex's
    # 1,048,576-character cap. Refuse well below it, before anything is dispatched.
    $maxPromptChars = 400000
    $limitText = [System.Environment]::GetEnvironmentVariable('DT_BUILD_PROMPT_MAX_CHARS')
    $parsedLimit = 0
    if ($limitText -and [int]::TryParse($limitText, [ref]$parsedLimit) -and $parsedLimit -gt 0) { $maxPromptChars = $parsedLimit }
    if ($promptText.Length -gt $maxPromptChars) {
        throw "CLAUDE_INVOKE_FAIL: PROMPT_TOO_LARGE: the prompt is $($promptText.Length) characters, over the $maxPromptChars limit. Pass file paths with sha256 pins and let the worker read and hash them itself; never paste sources, evidence packets or histories."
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
            throw "CLAUDE_INVOKE_FAIL: prompt must contain RUN_ID and chunk_id identity headers."
        }
        $promptRunId = $runMatch.Groups[1].Value.Trim()
        $promptChunkId = $chunkMatch.Groups[1].Value.Trim()
    }
    if ($SelectionReason -match '[\r\n]') {
        throw "CLAUDE_INVOKE_FAIL: -SelectionReason must be one line."
    }
    $SelectionReason = $SelectionReason.Trim()
    if ([string]::IsNullOrWhiteSpace($SelectionReason)) {
        throw "CLAUDE_INVOKE_FAIL: substantive invocation requires -SelectionReason. Report the selected model and this reason in chat before dispatch."
    }
    if ($SelectionReason.Length -gt 240) {
        throw "CLAUDE_INVOKE_FAIL: -SelectionReason must be 240 characters or fewer."
    }
}

$repoRoot = Resolve-SkillRepoRoot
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

. (Join-Path $repoRoot "scripts\claude-cli-result.ps1")
. (Join-Path $repoRoot "scripts\resolve-codex-model.ps1")
. (Join-Path $repoRoot "scripts\model-router\resolve-model.ps1")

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
    if (-not $RouterResolution -and $FrontierRequest) { $RouterResolution = Get-RouterReservedFrontierPick -RequestId $FrontierRequest -Category $Category -Lane 'claude' -Protected $isProtected }
    $routerPick = if ($RouterResolution) { $RouterResolution } else {
        Resolve-RouterModel -Category $Category -Lane claude -FrontierRequest $FrontierRequest -Protected:$isProtected @routingDifficultyArgs -EscalateFrom $escalatedFrom -RetryAtHardFrom $RetryAtHardFrom -SendAlerts:(-not $Scrutiny) -ChatToStderr:$Json
    }
}
catch { throw "CLAUDE_INVOKE_FAIL: model router failed: $($_.Exception.Message)" }
if (Get-DispatchValue $routerPick 'difficulty') { $resolvedDifficulty = $routerPick.difficulty }
Assert-RouterNamedModel -Model $Model -Resolution $routerPick -RequestId $FrontierRequest -ByNameRequest:$ByNameRequest -SelectionReason $SelectionReason
if (Assert-RouterDispatchPick -Resolution $routerPick -Model $Model -RequestId $FrontierRequest -CallerResolution:([bool]$RouterResolution) -ByNameRequest:$ByNameRequest -SelectionReason $SelectionReason) { $SingleDispatch = $true }
if ($Model) { $named = Get-RouterNamedModel $Model; if ($named) { $Model = $named.model } }
$DispatchContext.category = $Category
if ($routerPick.status -eq 'wait' -and ([string]::IsNullOrWhiteSpace($Model) -or (Get-RouterVendorBlocked -Vendor claude))) {
    $waitReason = "ROUTER_WAIT: $($routerPick.reason)"
    if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
        $waitProvenance = [pscustomobject]@{
            approval_operation = $ApprovalOperation; attempt = $Attempt
            pass = $false; preflight = [bool]$Preflight; lane = 'claude'; tier = $Tier; effort = $Effort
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
if ([string]::IsNullOrWhiteSpace($Model)) {
    $resolvedModel = [string]$routerPick.model
    $routerReason = [string]$routerPick.reason
}
else {
    $resolvedModel = $Model
    $routerReason = "Explicit -Model override; router pick was $($routerPick.model) ($($routerPick.reason))"
}
if ($runPinActive) { $routerReason = 'run pin' }
$selectionLabel = $Category + $(if ($isProtected) { ', protected' } else { '' }) + $(if ($escalatedFrom) { ", escalated from $escalatedFrom" } else { '' })
$disclosureLine = if ($Preflight) { $null } else {
    "MODEL_SELECTION: $promptChunkId -> $resolvedModel ($selectionLabel, effort $Effort): $SelectionReason; router: $routerReason"
}
. (Join-Path $PSScriptRoot 'model-selection.ps1')
Publish-DtJobModelSelection -Line $disclosureLine -Model $resolvedModel -Vendor 'claude' -Effort $Effort

$claudeCli = Get-ClaudeCliPath
Assert-RouterTestCliPath -Path $claudeCli
# The exact model version the CLI reports; null until a run is parsed.
$actualModel = $null

$temporaryOutput = $false
if ($Preflight -and [string]::IsNullOrWhiteSpace($OutputPath)) {
    $OutputPath = Join-Path ([System.IO.Path]::GetTempPath()) ("dt-build-claude-preflight-{0}.md" -f ([guid]::NewGuid().ToString('N')))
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
    (Get-FileHash -LiteralPath $PromptPath -Algorithm SHA256).Hash.ToLowerInvariant()
}
$dispatchedPromptSha256 = if ($Preflight) { $promptSha256 } else {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([System.Text.UTF8Encoding]::new($false).GetBytes($prompt))).ToLowerInvariant()
}
if ($ReadExtract) {
    $readResult = Invoke-BoundedReadWorker -Vendor 'claude' -CliPath $claudeCli -ProjectPath $projectRoot -OutputPath $OutputPath -Prompt $prompt -PromptPath $PromptPath -Model $resolvedModel -Effort $Effort -TimeoutMs $TimeoutMs -ReadMaxToolCalls $ReadMaxToolCalls -ReadMaxTurns $ReadMaxTurns -ReadMaxInputTokens $ReadMaxInputTokens -ReadMaxMs $ReadMaxMs -Context $DispatchContext -Resolution $routerPick -SelectionReason $SelectionReason
    if ($Json) { $readResult | ConvertTo-Json -Depth 40 } else { $readResult }
    return
}
# Preflight needs no tool access; a build chunk needs file writes and test
# commands without interactive prompts, mirroring Codex's workspace-write sandbox.
$permissionMode = if ($Preflight -or $Scrutiny) { 'default' } else { 'bypassPermissions' }
# Slim session: no MCP servers and only the built-in tools a chunk needs. This
# cuts the cold-start context (measured 2026-09-19: 42K -> 25K tokens) and removes
# the Agent tool, so a chunk cannot spawn nested agents outside the tier policy.
# -ReadOnly (verifier/review chunks) also drops the file-writing tools; managed
# verifiers keep Bash to run tests, an ad hoc read-only call has no such need.
$toolList = if ($Scrutiny) { '' } elseif ($Preflight) { 'Read' } elseif ($AdHoc -and $ReadOnly) { 'Read,Glob,Grep' } elseif ($ReadOnly) { 'Bash,Read,Glob,Grep' } else { 'Bash,Read,Edit,Write,Glob,Grep' }
if ($AdHoc -and -not $Preflight -and -not $Scrutiny) { $toolList += ',WebSearch,WebFetch' }
$args = @(
    '-p',
    '--model', $resolvedModel,
    '--permission-mode', $permissionMode,
    '--output-format', 'json',
    '--strict-mcp-config',
    '--tools', $toolList
)

if ($Effort) { $args = @($args[0..2]) + @('--effort', $Effort) + @($args[3..($args.Count - 1)]) }

$probeStartedAt = [datetimeoffset]::UtcNow
$dispatchStarted = [datetimeoffset](& $script:RouterDiagnosisClock)
$dispatchId = $DispatchContext.dispatch_id
$diagnosis = $null
$dispatchDiagnosis = $null
$backupPick = $null
$unexplainedRetried = $false
$singleDispatchRefused = $null
$dispatchCount = 0
$workerOrphansStopped = [System.Collections.Generic.List[object]]::new()
$started = Get-Date
$proc = $null
$outputInvocation = $null
$streamPath = "$OutputPath.stream.log"
$provenancePath = "$OutputPath.provenance.json"
$provenanceWritten = $false
$workerIo = $null
Set-DispatchSignalEvidencePath -Path $provenancePath

if (-not $DispatchContext.requested_model) { $DispatchContext.requested_model = $resolvedModel }
if (-not $temporaryOutput) {
    Write-RouterDispatchEvidence -Path $provenancePath -Record ([pscustomobject]@{resolved_model=$routerPick.model;lane='claude';effort=$Effort;difficulty=$resolvedDifficulty}) -Context $DispatchContext -Phase started
}
$exitCode = $null
$timedOut = $false

$startCommit = if (-not $Preflight -and -not $ReadOnly) {
    Get-WorkerStartCommit -Tree $projectRoot
} else { $null }

try {
    $outputInvocation = New-ClaudeCliInvocation
    $args += $outputInvocation.Arguments
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    . (Join-Path $repoRoot 'scripts/worker-session.ps1')
    Set-WorkerSessionEnvironment -StartInfo $startInfo
    $startInfo.Environment.Remove('DT_BUILD_LEAN_BOOTSTRAP') | Out-Null
    # Generate for the worker's actual tree, never the coordinator's cwd. Keep the existing
    # job-specific tool list, MCP flags and model selection in both context modes.
    $workerRulesPath = "$OutputPath.instructions.md"
    $workerLean = $false
    if (-not $Preflight -and $env:DT_BUILD_FULL_CONTEXT -ne '1') {
        $built = & pwsh -NoProfile -NonInteractive -File (Join-Path $PSScriptRoot 'build-orchestrator-rules.ps1') -WorkDir $projectRoot -OutPath $workerRulesPath 2>&1
        if ($LASTEXITCODE -eq 0) {
            $startInfo.Environment['CLAUDE_CODE_DISABLE_CLAUDE_MDS'] = '1'
            $args += @('--append-system-prompt-file', $workerRulesPath, '--disable-slash-commands')
            $workerLean = $true
        }
        else {
            # Missing canonical rules must restore normal instruction loading, including
            # when this wrapper was itself started by a lean Claude coordinator.
            $startInfo.Environment.Remove('CLAUDE_CODE_DISABLE_CLAUDE_MDS') | Out-Null
            [Console]::Error.WriteLine("lean worker start skipped: $($built -join ' ')")
        }
    }
    else { $startInfo.Environment.Remove('CLAUDE_CODE_DISABLE_CLAUDE_MDS') | Out-Null }
    # --tools is variadic. End options before the prompt (supplied on stdin here).
    $args += '--'
    # Claude Code strips its sign-in token from tool shells; restore it on the child only (never logged).
    $null = Set-ClaudeHeadlessAuth -StartInfo $startInfo
    $cliExtension = [System.IO.Path]::GetExtension($claudeCli).ToLowerInvariant()
    $prefixArgs = @()
    if ($cliExtension -in @('.cmd', '.bat')) {
        $startInfo.FileName = $env:ComSpec
        $quotedCli = '"' + $claudeCli.Replace('"', '""') + '"'
        $quotedArgs = @($args | ForEach-Object { '"' + ([string]$_).Replace('"', '\"') + '"' })
        $prefixArgs = @('/d', '/s', '/c', ($quotedCli + ' ' + ($quotedArgs -join ' ')))
        $args = @()
    }
    elseif ($cliExtension -eq '.ps1') {
        $startInfo.FileName = 'pwsh'
        $prefixArgs = @(Get-Utf8PowerShellArguments -ScriptPath $claudeCli)
    }
    else {
        $startInfo.FileName = $claudeCli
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
    if (-not $Preflight) { $startInfo.Environment['DT_BUILD_LOG_DIR'] = Get-WorkerLogDirectory -ProjectRoot $projectRoot -OutputPath $OutputPath -Label 'claude' }
    foreach ($arg in @($prefixArgs) + @($args)) { [void]$startInfo.ArgumentList.Add($arg) }
    $workerIo = Set-DispatchWorkerFileStdio -StartInfo $startInfo
    $null = Set-WorkerOwnSession -StartInfo $startInfo

    :dispatch do {
    $pendingStop = Get-DispatchWorkerStop -ExitCode 0
    if ($pendingStop) {
        throw "CLAUDE_INVOKE_STOPPED: $($pendingStop.signal). Redacted stream: $streamPath"
    }
    $diagnosis = $null
    $dispatchDiagnosis = $null
    if ($proc) { $proc.Dispose() }
    # Never accept a retained message from an earlier failed launch.
    Remove-Item -LiteralPath $OutputPath -Force -ErrorAction SilentlyContinue
    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $startInfo
    if ($SingleDispatch -and $dispatchCount -ge 1) { throw "CLAUDE_INVOKE_FAIL: -SingleDispatch refused a second child launch." }
    $null = Initialize-WorkerProcessJob
    $frontierLaunch = Start-RouterFrontierDispatch -Resolution $routerPick -DispatchId $dispatchId
    if ($workerIo) { Write-DispatchWorkerPrompt -Io $workerIo -Prompt $prompt }
    try {
    if (-not $proc.Start()) { throw "CLAUDE_INVOKE_FAIL: failed to start claude CLI." }
    } catch { Undo-RouterFrontierReservation -Resolution $routerPick -DispatchId $dispatchId; throw }
    $dispatchCount++

    # Non-Linux platforms drain both pipes before writing stdin to avoid deadlock.
    $stdoutTask = if (-not $workerIo) { $proc.StandardOutput.ReadToEndAsync() }
    $stderrTask = if (-not $workerIo) { $proc.StandardError.ReadToEndAsync() }
    $stdinTask = if (-not $workerIo) { $proc.StandardInput.WriteAsync($prompt) }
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

    # claude -p returns a JSON envelope on stdout (final message + modelUsage naming
    # the exact model version that ran); stderr is the stream log.
    $cliResult = $null
    $cliResultError = $null
    if (-not $timedOut -and $exitCode -eq 0) {
        try { $cliResult = $outputInvocation.ReadResult($stdout, $resolvedModel) }
        catch { $cliResultError = $_.Exception.Message }
    }
    if ($cliResult) { $actualModel = $cliResult.resolved_model }
    $lastMessage = Invoke-SecretRedaction -Text $(if ($cliResult) { $cliResult.result } else { '' })
    $streamText = Invoke-SecretRedaction -Text $stderr
    if (-not $cliResult) { $streamText += "`n--- stdout ---`n" + (Invoke-SecretRedaction -Text $stdout) }
    [System.IO.File]::WriteAllText($streamPath, $streamText)
    [System.IO.File]::WriteAllText($OutputPath, $lastMessage)

    $failureReason = ''
    $failureCategory = $null
    $shapeErrors = @()
    $reportVersionWarning = $null
    if ($workerStop) {
        $failureReason = "CLAUDE_INVOKE_STOPPED: $($workerStop.signal). Redacted stream: $streamPath"
        $failureCategory = 'stopped'
    }
    elseif ($timedOut) {
        $failureReason = "CLAUDE_INVOKE_TIMEOUT: claude -p exceeded ${TimeoutMs}ms and its process tree was terminated. Redacted stream: $streamPath"
        $failureCategory = 'tooling'
    }
    elseif ($exitCode -ne 0) {
        $failureReason = "CLAUDE_INVOKE_FAIL: claude -p exited $exitCode. Redacted stream: $streamPath"
        $failureCategory = 'tooling'
    }
    elseif ($cliResultError) {
        $failureReason = "CLAUDE_INVOKE_FAIL: $cliResultError Redacted stream: $streamPath"
        $failureCategory = 'tooling'
    }
    elseif ($cliResult.is_error) {
        $failureReason = "CLAUDE_INVOKE_FAIL: claude -p reported is_error. Redacted stream: $streamPath"
        $failureCategory = 'tooling'
    }
    elseif ([string]::IsNullOrWhiteSpace($lastMessage)) {
        $failureReason = "CLAUDE_INVOKE_FAIL: claude -p returned no final message. Redacted stream: $streamPath"
        $failureCategory = 'model-output'
    }
    elseif ($Preflight -and $lastMessage.Trim() -ne 'OK') {
        $failureReason = "CLAUDE_PREFLIGHT_FAIL: expected OK, received '$($lastMessage.Trim())'. Redacted stream: $streamPath"
        $failureCategory = 'model-output'
    }
    elseif (-not $Preflight -and -not $Scrutiny -and -not $AdHoc) {
        $shape = Get-ReportShapeResult -Text $lastMessage -RunId $promptRunId -ChunkId $promptChunkId -ExpectedAttempt $Attempt
        $shapeErrors = @($shape.errors)
        $reportVersionWarning = $shape.warning
        if ($shapeErrors.Count -gt 0) {
            $failureReason = "CLAUDE_OUTPUT_INVALID: $($shapeErrors -join '; '). Redacted output: $OutputPath"
            $failureCategory = 'model-output'
        }
    }

    $limitBlock = $null
    if (-not $workerStop -and -not $timedOut -and ($exitCode -ne 0 -or $cliResultError -or ($cliResult -and $cliResult.is_error))) {
        $claudeErrorText = $stderr
        try {
            $errorEnvelope = $stdout | ConvertFrom-Json -Depth 40 -ErrorAction Stop
            if ($errorEnvelope.PSObject.Properties['error'] -and $errorEnvelope.error) {
                $claudeErrorText += "`n" + [string]$errorEnvelope.error
            }
            if ($errorEnvelope.PSObject.Properties['is_error'] -and $errorEnvelope.is_error -and
                $errorEnvelope.PSObject.Properties['result'] -and
                (-not $errorEnvelope.PSObject.Properties['subtype'] -or $errorEnvelope.subtype -ne 'error_max_turns')) {
                $claudeErrorText += "`n" + [string]$errorEnvelope.result
            }
        } catch { }
        $refusal = Test-RouterLimitRefusal -Vendor claude -Text $claudeErrorText
        if ($refusal.refused) {
            $blockArgs = @{ Vendor='claude'; Reason='usage-limit refusal from claude -p' }
            if ($refusal.reset_at_utc) { $blockArgs.ResetAtUtc = [datetimeoffset]$refusal.reset_at_utc }
            $limitBlock = Add-RouterVendorBlock @blockArgs
            $quotaUsage = Get-RouterCachedWeeklyUsage -Vendor claude
            $quotaPercent = Format-RouterUsageText -Usage $quotaUsage
            if (-not $quotaPercent) { $quotaPercent = 'unknown% used / unknown% left' }
            $failureReason = "ROUTER_LIMIT: claude at its usage limit ($quotaPercent); $(Format-RouterResumeAfterEt -AtUtc ([datetimeoffset]$limitBlock.reset_at_utc) -Source $limitBlock.resume_after_source)"
            $failureCategory = 'environment'
        }

        elseif ($exitCode -ne 0) {
            $dispatchDiagnosis = Resolve-RouterDispatchFailure -Vendor claude -ErrorText $claudeErrorText
            if (Get-DispatchSignalReceipt) { continue dispatch }
            $diagnosis = $dispatchDiagnosis.verdict
            $failureCategory = 'environment'
            # Only nonterminal events need a wrapper row; terminal events come from provenance.
            $appendEvent = {
                $row = [ordered]@{
                    key = ($dispatchId + ':' + [guid]::NewGuid().ToString('N')); at = ([datetimeoffset](& $script:RouterDiagnosisClock)).ToUniversalTime().ToString('o')
                    run_id = $(if ($Preflight) { 'preflight' } else { $promptRunId }); repo = $outcomeRepo
                    lane = 'claude'; model = $resolvedModel; category = $Category; attempt = $Attempt
                    pass = $false; escalated = $false; failure_category = 'environment'; diagnosis = $diagnosis; source = 'dt-build'; tier = $Tier
                }
                $row.source = 'dispatch-event'
                Add-RouterOutcomeBestEffort -Row $row
            }
            if ($SingleDispatch -and $diagnosis -in @('offline', 'unexplained')) {
                # Both branches would relaunch the child; single-dispatch fails closed instead.
                $singleDispatchRefused = $diagnosis
                $failureCategory = 'single-dispatch-refused'
                $failureReason = "CLAUDE_SINGLE_DISPATCH_REFUSED: ${diagnosis}: -SingleDispatch launches exactly one child, so no recovery wait or second dispatch was attempted."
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
                        $dispatchDiagnosis = Resolve-RouterDispatchFailure -Vendor claude -ErrorText ''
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
                            $backupPick = Resolve-RouterModel -Category $Category -Lane codex -Protected:$isProtected @routingDifficultyArgs -SkipModelCheck -SendAlerts -ChatToStderr:$Json
                            $failureReason = 'ROUTER_VENDOR_INCIDENT'
                            break
                        }
                        continue dispatch
                    }
                    $failureReason = 'ROUTER_OFFLINE'
                }
                'vendor_incident' {
                    $backupPick = Resolve-RouterModel -Category $Category -Lane codex -Protected:$isProtected @routingDifficultyArgs -SkipModelCheck -SendAlerts -ChatToStderr:$Json
                    $failureReason = 'ROUTER_VENDOR_INCIDENT'
                }
                'unexplained' {
                    if (-not $unexplainedRetried) { & $appendEvent; $unexplainedRetried = $true; continue dispatch }
                    $failureReason = 'ROUTER_UNEXPLAINED'
                    $key = 'vendor-error:claude:' + $dispatchId
                    $message = Get-RouterAlertMessage -Key $key -Model $resolvedModel -Category $Category -ErrorText $claudeErrorText -Checks $dispatchDiagnosis.checks -ArtifactPath $provenancePath -PromptText $prompt -InvocationText ($startInfo.ArgumentList -join ' ')
                    $null = Send-RouterAlert -Key $key -Message $message -Vendor claude -ErrorText $claudeErrorText -Probe:$Preflight -ChatToStderr:$Json
                }
            } }
        }
    }

    break
    } while ($true)
    if ($failureReason -in @('ROUTER_OFFLINE','ROUTER_VENDOR_INCIDENT','ROUTER_UNEXPLAINED')) {
        $failureCategory = 'environment'
    } else {
        $diagnosis = $null
        $dispatchDiagnosis = $null
    }

    $cliVersion = if ([System.IO.Path]::GetExtension($claudeCli).ToLowerInvariant() -eq '.ps1') {
        ($null | & pwsh -NoProfile -File $claudeCli --version 2>&1) -join ' '
    } else { ($null | & $claudeCli --version 2>&1) -join ' ' }

    # The CLI's session id locates its persisted transcript for the router's interrupt scan (AI-179).
    $claudeSessionId = $null
    try {
        $envelope = [string]$stdout | ConvertFrom-Json -Depth 40 -ErrorAction Stop
        if ($envelope -isnot [array] -and $envelope.PSObject.Properties['session_id'] -and [string]$envelope.session_id -match '^[0-9a-fA-F-]{8,64}$') { $claudeSessionId = [string]$envelope.session_id }
    } catch { }
    $changedFileCheck = if ($startCommit) { Get-WorkerChangedFiles -Tree $projectRoot -StartCommit $startCommit -ReportPath $OutputPath } else { $null }
    $result = [pscustomobject]@{
        approval_operation = $ApprovalOperation
        start_commit = $startCommit
        write_mode = [bool](-not $ReadOnly -and -not $Preflight)
        actual_changed_files = @(if ($changedFileCheck) { $changedFileCheck.actual_changed_files })
        warnings = @(if ($changedFileCheck) { $changedFileCheck.warnings })
        pass                = [string]::IsNullOrWhiteSpace($failureReason)
        preflight           = [bool]$Preflight
        lane                = 'claude'
        effort              = $Effort
        tier                = $Tier
        workstation = $workstation
        dispatched_at_utc = $started.ToUniversalTime().ToString('o')
        difficulty          = $resolvedDifficulty
        difficulty_reason   = $(if ($resolvedDifficulty) { $DifficultyReason } else { $null })
        retry_at_hard_from  = $RetryAtHardFrom
        category            = $Category
        protected           = $isProtected
        escalated_from      = $escalatedFrom
        router_reason       = $routerReason
        router_table_source = $routerPick.table_source
        router_table_date   = $routerPick.table_date
        job                 = $routerPick.job
        vendor              = $routerPick.vendor
        requested_model     = $resolvedModel
        resolved_model      = $routerPick.model
        models_used         = @(if ($cliResult) { $cliResult.models_used })
        total_cost_usd      = if ($cliResult) { $cliResult.total_cost_usd } else { $null }
        selection_reason    = if ($Preflight) { $null } else { $SelectionReason }
        disclosure_line     = $disclosureLine
        permission_mode     = $permissionMode
        tools               = $toolList
        lean_context        = $workerLean
        instructions_path   = $(if ($workerLean -and -not $temporaryOutput) { $workerRulesPath } else { $null })
        mcp_servers         = 'none (--strict-mcp-config)'
        attempt             = $Attempt
        claude_cli_version  = $cliVersion
        duration_ms         = $durationMs
        timeout_ms          = $TimeoutMs
        prompt_sha256       = $promptSha256
        dispatched_prompt_sha256 = $dispatchedPromptSha256
        output_sha256       = if (Test-Path -LiteralPath $OutputPath) { (Get-FileHash -LiteralPath $OutputPath -Algorithm SHA256).Hash.ToLowerInvariant() } else { $null }
        output_path         = if ($temporaryOutput -or -not (Test-Path -LiteralPath $OutputPath)) { $null } else { (Resolve-Path -LiteralPath $OutputPath).Path }
        stream_log_path     = if ($temporaryOutput -or -not (Test-Path -LiteralPath $streamPath)) { $null } else { (Resolve-Path -LiteralPath $streamPath).Path }
        claude_session_id   = $claudeSessionId
        failure_category    = $failureCategory
        dispatch_count      = $dispatchCount
        single_dispatch     = [bool]$SingleDispatch
        process_custody     = $script:WorkerJobState
        orphans_stopped     = @($workerOrphansStopped.ToArray())
        single_dispatch_refused_branch = $singleDispatchRefused
        diagnosis              = $diagnosis
        dispatch_diagnosis     = $dispatchDiagnosis
        backup_pick            = $backupPick
        dispatch_id            = $dispatchId
        vendor_block        = $limitBlock
        termination_reason  = $failureReason
        output_shape_errors = @($shapeErrors)
        report_version_warning = $reportVersionWarning
    }

    if ($Preflight -and $result.pass) {
        try { Complete-RouterProbeRecovery -Vendor claude -StartedAt $probeStartedAt }
        catch { [Console]::Error.WriteLine('ROUTER_ALERT_RECOVERY_FAILED: claude') }
    }
    if ($Preflight -and -not $result.pass) {
        Add-RouterPreflightOutcome -DispatchId $dispatchId -Repo $outcomeRepo -Tier $Tier -Lane 'claude' -Model $resolvedModel -Category $Category -Attempt $Attempt -FailureCategory $failureCategory -Diagnosis $diagnosis
    }
    Set-DispatchWorkerStopFields -Record $result -Stop $workerStop
    if (-not $temporaryOutput) {
        Write-RouterDispatchEvidence -Path $provenancePath -Record $result -Context $DispatchContext -ExitCode $exitCode -ActualModel $actualModel -Usage $(if ($cliResult) { $cliResult.models_used } else { $null })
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
        $durationMs = [int][Math]::Round(((Get-Date) - $started).TotalMilliseconds)
        $fallback = [pscustomobject]@{
            approval_operation = $ApprovalOperation; attempt = $Attempt
            pass = $false; preflight = [bool]$Preflight; lane = 'claude'; tier = $Tier; effort = $Effort
            workstation = $workstation; dispatched_at_utc = [datetimeoffset]::UtcNow.ToString('o'); difficulty = $resolvedDifficulty; difficulty_reason = $(if ($resolvedDifficulty) { $DifficultyReason } else { $null }); retry_at_hard_from = $RetryAtHardFrom
            category = $Category; protected = $isProtected; escalated_from = $escalatedFrom
            router_reason = $routerReason; router_table_source = $routerPick.table_source; router_table_date = $routerPick.table_date
            job = $routerPick.job; vendor = $routerPick.vendor
            requested_model = $resolvedModel; resolved_model = $routerPick.model
            selection_reason = if ($Preflight) { $null } else { $SelectionReason }
            disclosure_line = $disclosureLine
            duration_ms = $durationMs; timeout_ms = $TimeoutMs
            prompt_sha256 = $promptSha256
            dispatched_prompt_sha256 = $dispatchedPromptSha256
            output_path = $OutputPath; stream_log_path = if (Test-Path -LiteralPath $streamPath) { $streamPath } else { $null }
            failure_category = 'tooling'; termination_reason = (Invoke-SecretRedaction -Text $_.Exception.Message)
            dispatch_count = $dispatchCount; single_dispatch = [bool]$SingleDispatch; single_dispatch_refused_branch = $singleDispatchRefused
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
    if ($outputInvocation) { $outputInvocation.Dispose() }
    if ($proc) { $proc.Dispose() }
    if ($temporaryOutput) {
        Remove-Item -LiteralPath $OutputPath, "$OutputPath.stream.log", "$OutputPath.instructions.md" -Force -ErrorAction SilentlyContinue
    }
}
