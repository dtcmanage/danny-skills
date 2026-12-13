param(
    [Parameter(Mandatory)][string]$RoadmapPath,
    [Parameter(Mandatory)][string]$MilestoneId,
    [Parameter(Mandatory)][string]$WorkingTree,
    [switch]$RunTests,
    [string]$RunFolder,
    [string]$BaseRef,
    [switch]$WriteMode,
    [switch]$SkipMovedPathCheck,
    [string[]]$MovedPathExclude = @(),
    [ValidateRange(1000, 14400000)][int]$CommandTimeoutMs = 600000,
    [string]$DispatchId,
    [string]$ProvenancePath,
    [string]$BuilderReportPath,
    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# verify-milestone-acceptance.ps1
# -------------------------------
# Deterministic per-milestone acceptance gate. Parses the roadmap.md verification
# manifest, extracts the procedure for the named milestone, identifies the
# artifacts the procedure names (test files, pytest commands, script invocations),
# and verifies each one against the working tree. With -RunTests, runs the named
# pytest/python commands and folds their exit codes into the verdict.
#
# Returns JSON shaped to feed scripts/build-acceptance-ledger.ps1.
#
# Exit codes:
#   0 -- accepted (status == PASS) or artifact-only inspection completed
#   1 -- blocked (status == BLOCKED) -- either artifacts missing or tests failed
#   2 -- usage/contract error (roadmap unparseable, milestone not found, etc.)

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

function Read-RoadmapText {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "ROADMAP_NOT_FOUND: $Path"
    }
    return [System.IO.File]::ReadAllText($Path)
}

function Get-SectionText {
    param([string]$RoadmapText, [string]$Header)
    # Capture from `## <Header>` (newline-anchored) up to next `## ` or end.
    $pattern = '(?ms)^##\s+' + [regex]::Escape($Header) + '\s*\n(.*?)(?=^##\s|\z)'
    $m = [regex]::Match($RoadmapText, $pattern)
    if (-not $m.Success) {
        throw "ROADMAP_SECTION_MISSING: ## $Header"
    }
    return $m.Groups[1].Value
}

function Parse-MarkdownTableRows {
    # Returns array of ordered hashtables keyed by header column name.
    param([string]$SectionText)
    $lines = $SectionText -split "(`r`n|`n)" | Where-Object { $_ -match '^\|' }
    if ($lines.Count -lt 2) { return @() }
    $headerCells = ($lines[0] -split '\|') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' }
    $rows = @()
    for ($i = 2; $i -lt $lines.Count; $i++) {
        $cells = ($lines[$i] -split '\|') | ForEach-Object { $_.Trim() }
        # Preserve empty optional cells (including exclusive_reason); discard
        # only the table's leading and trailing delimiters.
        $cells = @($cells | Select-Object -Skip 1)
        if ($lines[$i].TrimEnd().EndsWith('|')) { $cells = @($cells | Select-Object -SkipLast 1) }
        if ($cells.Count -eq 0) { continue }
        if ($cells.Count -lt $headerCells.Count) { continue }
        $row = [ordered]@{}
        for ($c = 0; $c -lt $headerCells.Count; $c++) {
            $row[$headerCells[$c]] = $cells[$c]
        }
        $rows += [pscustomobject]$row
    }
    return $rows
}

# NOTE: The body of Extract-NamedArtifacts below is the source-of-truth
# definition of what counts as a "runnable" artifact / command for this gate.
# A byte-identical copy lives at repo-level `scripts/extract-named-artifacts.ps1`
# and is dot-sourced by `skills/dt-roadmap/scripts/roadmap-validator.ps1` so the
# producer's validator enforces the same definition the consumer's gate enforces.
# If you change the regex here, also change the shared helper in the same release
# (and vice versa). The gate keeps an inline copy so it has no external
# dependency at run time; the shared helper exists for new consumers.
function Extract-NamedArtifacts {
    # Commands require an explicit code/command boundary. Never search prose for
    # a runner: removing `-n 8` from prose can otherwise invent `pytest green`.
    param([string]$Text)
    $artifacts = New-Object System.Collections.Generic.List[string]
    $commands = New-Object System.Collections.Generic.List[string]

    $snippets = [Collections.Generic.List[string]]::new()
    $fencePattern = '(?ms)^\s*(?<fence>`{3,}|~{3,})[^\r\n]*\r?\n(?<code>.*?)^\s*\k<fence>\s*$'
    foreach ($fence in [regex]::Matches($Text, $fencePattern)) {
        foreach ($line in ($fence.Groups['code'].Value -split '\r?\n')) { $snippets.Add($line.Trim()) }
    }
    $outsideFences = [regex]::Replace($Text, $fencePattern, ' ')
    foreach ($span in [regex]::Matches($outsideFences, '(?<!`)(?<ticks>`{1,2})(?!`)(?<code>[^\r\n]*?)\k<ticks>(?!`)')) {
        $snippets.Add($span.Groups['code'].Value.Trim())
    }
    # Command-marked values consume their line verbatim, preserving quoted paths.
    # If backticks supply the boundary, the span above already supplies the value.
    foreach ($marked in [regex]::Matches($outsideFences, '(?im)^\s*(?:[-*]\s+)?(?:\*\*)?(?:Test Command|Command|Runnable Command)(?:\*\*)?\s*:\s*(?:\*\*)?(?<code>[^\r\n]+)$')) {
        $candidate = $marked.Groups['code'].Value.Trim()
        if (-not $candidate.StartsWith('`')) { $snippets.Add($candidate) }
    }
    foreach ($candidate in $snippets) {
        # Whole-string command (pytest ..., python ...) -- treat as command.
        if ($candidate -match '^(?:(?:pytest|python(?:3(?:\.\d+)?)?|pwsh|powershell|node|npm|npx|pnpm|bun|bash|sh|uv|make|go|cargo)(?=\s|$)|\./\S)') {
            $commands.Add($candidate) | Out-Null
            # Also extract any file paths inside it.
            $pathMatches = [regex]::Matches($candidate, '(?<![A-Za-z0-9_./\\-])(?:tests|scripts|backend|workers|policy|classifier)/[A-Za-z0-9_./-]+\.(?:py|ts|json|js|ps1)(?![A-Za-z0-9_./-])')
            foreach ($p in $pathMatches) { $artifacts.Add($p.Value) | Out-Null }
            continue
        }
        # Looks like a file path?
        if ($candidate -match '^(?:[A-Za-z0-9_-]+/)+[A-Za-z0-9_.-]+\.(?:py|ts|js|ps1|sh|md|yaml|yml|json|html|sql)$') {
            $artifacts.Add($candidate) | Out-Null
        }
    }

    return [pscustomobject]@{
        artifacts = @($artifacts | Select-Object -Unique)
        commands  = @($commands | Select-Object -Unique)
    }
}

function Test-ArtifactPresence {
    param([string]$WorkingTree, [string[]]$Artifacts)
    $present = New-Object System.Collections.Generic.List[string]
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($a in $Artifacts) {
        $full = Join-Path $WorkingTree $a
        # Run evidence belongs to the roadmap/run folder even if a stale copy exists in the tree.
        if ($a -match '^(?:replay/|_runs/)') { $full = Join-Path $artifactRunFolder $a }
        if (Test-Path -LiteralPath $full) {
            $present.Add($a) | Out-Null
        } else {
            $missing.Add($a) | Out-Null
        }
    }
    return [pscustomobject]@{
        present = @($present)
        missing = @($missing)
    }
}

function Normalize-Command {
    # The roadmap convention names commands as Python ecosystem invocations:
    #   pytest tests/foo.py
    #   python scripts/foo.py
    # When we run those through `pwsh -NoProfile`, the user's profile-supplied
    # PATH entries (incl. venv Scripts/) are stripped, so the bare `pytest`
    # entry-point binary isn't found and every gate command exits 1 even when
    # the tests would otherwise pass. Transforming `pytest ` to
    # `python -m pytest ` keeps the invocation portable: `python` itself is
    # generally on the system PATH and the `-m pytest` module runner does not
    # depend on `Scripts/` being on PATH.
    param([string]$Command)
    $trimmed = $Command.TrimStart()
    if ($trimmed -match '^(pytest)(\s|$)') {
        return ("python -m " + $trimmed)
    }
    return $Command
}

function Remove-TempFileQuietly {
    # A test's orphaned grandchild can still hold the redirected output file after the
    # command exits. Cleanup must never change the verdict: retry briefly, then leave it.
    param([string]$Path)
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop }
            return
        } catch {
            if ($attempt -lt 5) { Start-Sleep -Milliseconds 200 }
        }
    }
}

function Invoke-NamedCommand {
    param([string]$WorkingTree, [string]$Command, [int]$TimeoutMs, [string]$ExclusiveReason, [string]$LogRoot)
    # Redirect to files instead of synchronously draining stdout and then stderr.
    # Sequential pipe reads can deadlock when both buffers fill (observed with a
    # high-volume Vitest run). File redirection also keeps the retained JSON small.
    $effectiveCommand = Normalize-Command -Command $Command
    $lockReady = $null
    if (-not [string]::IsNullOrWhiteSpace($ExclusiveReason)) {
        $lockPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../scripts/pytest-lock.ps1')).Replace("'", "''")
        $lockReady = Join-Path ([IO.Path]::GetTempPath()) ('pytest-ready-' + [guid]::NewGuid().ToString('N'))
        $readyQuoted = $lockReady.Replace("'", "''")
        $reasonQuoted = $ExclusiveReason.Replace("'", "''")
        $testEncoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($effectiveCommand))
        $effectiveCommand = "& '$lockPath' -Reason '$reasonQuoted' -ReadyFile '$readyQuoted' pwsh -NoProfile -EncodedCommand $testEncoded; exit `$LASTEXITCODE"
    }
    # Runtime callers supply the retained run folder and may override it with the
    # worker's log directory. Standalone callers (including AST-extracted probes)
    # must not borrow an inherited workstation log directory.
    if ([string]::IsNullOrWhiteSpace($LogRoot)) {
        $cacheRoot = [IO.Path]::GetFullPath((Join-Path $HOME '.cache'))
        $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
        $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
        # Honor cache-scoped TMPDIR/TMP/TEMP scratch supplied by the caller.
        # Default OS temp folders can live outside cache, including on Windows.
        if (-not $tempRoot.StartsWith($cacheRoot + [IO.Path]::DirectorySeparatorChar, $comparison)) {
            $tempRoot = Join-Path $cacheRoot 'danny-skills/tmp'
        }
        $LogRoot = Join-Path $tempRoot 'dt-build-acceptance-logs'
    }
    elseif ($env:DT_BUILD_LOG_DIR) { $LogRoot = $env:DT_BUILD_LOG_DIR }
    # Other invocations own their evidence; never age-delete their folders here.
    $logDir = Join-Path $logRoot ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    $stdoutFile = Join-Path $logDir 'stdout.log'
    $stderrFile = Join-Path $logDir 'stderr.log'
    function Get-LogTail([string]$Path) {
        # Bound lines and characters even for commands emitting one enormous line.
        $tail = (Get-Content -LiteralPath $Path -Tail 20) -join "`n"
        if ($tail.Length -gt 4000) { return $tail.Substring($tail.Length - 4000) }
        return $tail
    }
    $started = Get-Date
    $proc = $null
    try {
        # -EncodedCommand survives embedded quotes and spaces (a -Command "..."
        # wrapper truncates at the first inner double quote, e.g. quoted paths).
        # pwsh -EncodedCommand otherwise collapses a native child's nonzero exit
        # to 1. Preserve its actual status, while cmdlet failures still return 1.
        $payload = $effectiveCommand + "`n" + 'if (-not $?) { if ($LASTEXITCODE) { exit $LASTEXITCODE }; exit 1 }'
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($payload))
        $proc = Start-Process -FilePath "pwsh" `
            -ArgumentList @("-NoProfile", "-EncodedCommand", $encoded) `
            -WorkingDirectory $WorkingTree `
            -RedirectStandardOutput $stdoutFile `
            -RedirectStandardError $stderrFile `
            -NoNewWindow -PassThru

        if ($lockReady) {
            # Admission has the helper's separate 1800s limit and diagnostics.
            # The named check's execution timeout begins after its lock wait.
            $admissionDeadline = [DateTime]::UtcNow.AddSeconds(1830)
            while (-not $proc.HasExited -and -not (Test-Path -LiteralPath $lockReady)) {
                if ([DateTime]::UtcNow -ge $admissionDeadline) { throw 'PYTEST_LOCK_WAIT_TIMEOUT: see holder diagnostics in stderr.' }
                Start-Sleep -Milliseconds 100
            }
        }
        $completed = $proc.WaitForExit($TimeoutMs)
        if ($completed) { $proc.WaitForExit() } # Drain redirected stream events before reading files.
        $timedOut = -not $completed
        if ($timedOut) {
            try { $proc.Kill($true) } catch { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
            [void]$proc.WaitForExit(5000)
        }

        $stdoutTail = Get-LogTail $stdoutFile
        $stderrTail = Get-LogTail $stderrFile
        $exitCode = if ($timedOut) { 124 } else { $proc.ExitCode }
        $durationMs = [int][Math]::Round(((Get-Date) - $started).TotalMilliseconds)
        if ($exitCode -ne 0) {
            [Console]::Error.WriteLine("FAILED COMMAND (exit=$exitCode): $Command`nSTDOUT: $stdoutFile`n$stdoutTail`nSTDERR: $stderrFile`n$stderrTail")
        }
        return [pscustomobject]@{
            command            = $Command
            exclusive_reason   = $ExclusiveReason
            effective_command  = $effectiveCommand
            exit_code          = $exitCode
            timed_out          = $timedOut
            timeout_ms         = $TimeoutMs
            duration_ms        = $durationMs
            termination_reason = if ($timedOut) { "command_timeout" } else { "process_exit" }
            stdout_path        = $stdoutFile
            stderr_path        = $stderrFile
            stdout_tail        = $stdoutTail
            stderr_tail        = $stderrTail
        }
    } finally {
        if ($proc -and -not $proc.HasExited) { $proc.Kill($true); [void]$proc.WaitForExit(5000) }
        if ($proc) { $proc.Dispose() }
        if ($lockReady) { Remove-TempFileQuietly -Path $lockReady }
        # Keep logs as acceptance evidence, including failed invocations.
    }
}

. (Join-Path $PSScriptRoot 'acceptance-baseline.ps1')

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

if (-not (Test-Path -LiteralPath $WorkingTree)) {
    Write-Error "WORKING_TREE_NOT_FOUND: $WorkingTree"
    exit 2
}

$artifactRunFolder = if ($RunFolder) { [IO.Path]::GetFullPath($RunFolder) } else { Split-Path -Parent ([IO.Path]::GetFullPath($RoadmapPath)) }
$baseline = if ($RunTests) { New-AcceptanceBaseline -WorkingTree $WorkingTree } else { $null }
try {
$roadmapText = Read-RoadmapText -Path $RoadmapPath

try {
    $milestonesSection = Get-SectionText -RoadmapText $roadmapText -Header "Milestones"
    $verificationSection = Get-SectionText -RoadmapText $roadmapText -Header "Verification Manifest"
} catch {
    Write-Error $_.Exception.Message
    exit 2
}

$milestonesRows = Parse-MarkdownTableRows -SectionText $milestonesSection
$verificationRows = Parse-MarkdownTableRows -SectionText $verificationSection

$mid = $MilestoneId.ToUpperInvariant().Trim()
$milestoneRow = $milestonesRows | Where-Object { $_.id.ToString().ToUpperInvariant().Trim() -eq $mid } | Select-Object -First 1
# Pool EVERY verification-manifest row whose milestone-id matches the requested
# milestone. The gate evaluates all named checks for that milestone, not just
# the first one. (Prior behavior used `Select-Object -First 1`, which silently
# skipped any second/third CHK-* row even when the roadmap explicitly named
# them as load-bearing -- calibration event: 2026-05-27 db-durability build at
# file-sorter, where M02 reported PASS by only running CHK-M02-POPULATED-UPGRADE
# while CHK-M02-ROLLBACK and CHK-M02-STALE-V11-REGRESSION were skipped.)
$matchingVerificationRows = @($verificationRows | Where-Object { $_.'milestone-id'.ToString().ToUpperInvariant().Trim() -eq $mid })

if (-not $milestoneRow) {
    Write-Error "MILESTONE_NOT_FOUND: $MilestoneId not present in ## Milestones"
    exit 2
}
if ($matchingVerificationRows.Count -eq 0) {
    Write-Error "VERIFICATION_CHECK_NOT_FOUND: no chk-* row for milestone-id=$MilestoneId in ## Verification Manifest"
    exit 2
}

$acceptanceText = [string]$milestoneRow.'acceptance-checks'
$accept = Extract-NamedArtifacts -Text $acceptanceText

# Per-check evaluation. Each verification row in the manifest produces an
# independent breakdown (check_id, procedure_text, artifacts/commands named in
# its procedure cell, presence check against the working tree, command exit
# codes when -RunTests, and per-check blockers). The top-level rolled-up view
# below preserves the existing fields the ledger consumes.
$verificationChecks = New-Object System.Collections.Generic.List[object]
$allArtifactsList = New-Object System.Collections.Generic.List[string]
foreach ($a in $accept.artifacts) { if (-not $allArtifactsList.Contains($a)) { $allArtifactsList.Add($a) | Out-Null } }
$allCommandsList = New-Object System.Collections.Generic.List[string]
$allCommandResults = New-Object System.Collections.Generic.List[object]
$topBlockers = New-Object System.Collections.Generic.List[string]
$procedureTexts = New-Object System.Collections.Generic.List[string]
$anyCommandFailed = $false
$anyCommandRan = $false

# Milestone-level acceptance-text artifacts (not tied to any single check, but
# still required to be present in the working tree).
$acceptancePresence = Test-ArtifactPresence -WorkingTree $WorkingTree -Artifacts $accept.artifacts
foreach ($m in $acceptancePresence.missing) {
    $msg = "named artifact missing (from milestone acceptance text): $m"
    if (-not $topBlockers.Contains($msg)) { $topBlockers.Add($msg) | Out-Null }
}

foreach ($vRow in $matchingVerificationRows) {
    $checkId = [string]$vRow.'check-id'
    $procedureText = [string]$vRow.procedure
    $exclusiveReason = if ($vRow.PSObject.Properties['exclusive_reason'] -and $vRow.exclusive_reason -is [string]) { $vRow.exclusive_reason } else { $null }
    $procedureTexts.Add($procedureText) | Out-Null

    $extracted = Extract-NamedArtifacts -Text $procedureText
    $checkArtifacts = @($extracted.artifacts)
    $checkCommands = @($extracted.commands)
    $checkPresence = Test-ArtifactPresence -WorkingTree $WorkingTree -Artifacts $checkArtifacts

    foreach ($a in $checkArtifacts) {
        if (-not $allArtifactsList.Contains($a)) { $allArtifactsList.Add($a) | Out-Null }
    }
    foreach ($c in $checkCommands) {
        if (-not $allCommandsList.Contains($c)) { $allCommandsList.Add($c) | Out-Null }
    }

    $checkCommandResults = @()
    $checkTestStatus = "NOT_RUN"
    if ($RunTests) {
        if ($checkCommands.Count -eq 0) {
            $checkTestStatus = "NO_COMMAND_NAMED"
        } else {
            $anyFailedHere = $false
            foreach ($cmd in $checkCommands) {
                $r = Invoke-NamedCommand -WorkingTree $WorkingTree -Command $cmd -TimeoutMs $CommandTimeoutMs -ExclusiveReason $exclusiveReason -LogRoot (Join-Path $artifactRunFolder 'acceptance-logs')
                $baseResult = $null
                $identical = $false
                if ($baseline.available) {
                    $baseCommand = $cmd.Replace([IO.Path]::GetFullPath($WorkingTree), $baseline.path)
                    $baseResult = Invoke-NamedCommand -WorkingTree $baseline.path -Command $baseCommand -TimeoutMs $CommandTimeoutMs -ExclusiveReason $exclusiveReason -LogRoot (Join-Path $artifactRunFolder 'acceptance-logs')
                    $identical = Test-AcceptanceBaselineFailure -Current $r -Baseline $baseResult -WorkingTree $WorkingTree -BaselineTree $baseline.path
                }
                $baselineEvidence = [pscustomobject]@{
                    commit = $baseline.commit
                    ref = if ($baseline.available) { $baseline.ref } else { $null }
                    current_source_root = [IO.Path]::GetFullPath($WorkingTree)
                    baseline_source_root = if ($baseline.available) { $baseline.path } else { $null }
                    available = $baseline.available
                    result = $baseResult
                    identical_failure = $identical
                    current_fingerprint = Get-AcceptanceFailureFingerprint $r $WorkingTree
                    baseline_fingerprint = if ($baseResult) { Get-AcceptanceFailureFingerprint $baseResult $baseline.path } else { $null }
                    note = if ($identical) { 'PASS: identical failure reproduced on default branch; baseline floor applied.' } elseif (-not $baseline.available) { $baseline.reason } else { 'No baseline failure waiver.' }
                }
                $r | Add-Member -NotePropertyName baseline -NotePropertyValue $baselineEvidence
                $r | Add-Member -NotePropertyName "check_id" -NotePropertyValue $checkId -Force
                $checkCommandResults += $r
                $allCommandResults.Add($r) | Out-Null
                $anyCommandRan = $true
                if ($r.exit_code -ne 0 -and -not $r.baseline.identical_failure) { $anyFailedHere = $true; $anyCommandFailed = $true }
            }
            $checkTestStatus = if ($anyFailedHere) { "FAIL" } else { "PASS" }
        }
    }

    $checkBlockers = New-Object System.Collections.Generic.List[string]
    foreach ($m in $checkPresence.missing) {
        $msg = "named artifact missing: $m"
        $checkBlockers.Add($msg) | Out-Null
        $tagged = "[$checkId] $msg"
        if (-not $topBlockers.Contains($tagged)) { $topBlockers.Add($tagged) | Out-Null }
    }
    if ($checkTestStatus -eq "FAIL") {
        foreach ($r in $checkCommandResults | Where-Object { $_.exit_code -ne 0 -and -not $_.baseline.identical_failure }) {
            $msg = if ($r.timed_out) {
                "verification command timed out after $($r.timeout_ms)ms: $($r.command)"
            }
            else {
                "verification command failed (exit=$($r.exit_code)): $($r.command)"
            }
            $checkBlockers.Add($msg) | Out-Null
            $tagged = "[$checkId] $msg"
            if (-not $topBlockers.Contains($tagged)) { $topBlockers.Add($tagged) | Out-Null }
        }
    }
    if ($checkArtifacts.Count -eq 0 -and $checkCommands.Count -eq 0) {
        # This individual verification check names nothing runnable.
        $msg = "verification check names no concrete test file or command"
        $checkBlockers.Add($msg) | Out-Null
        $tagged = "[$checkId] $msg"
        if (-not $topBlockers.Contains($tagged)) { $topBlockers.Add($tagged) | Out-Null }
    }

    $verificationChecks.Add([pscustomobject]@{
        check_id          = $checkId
        procedure_text    = $procedureText
        artifacts_named   = $checkArtifacts
        artifacts_present = @($checkPresence.present)
        artifacts_missing = @($checkPresence.missing)
        commands_named    = $checkCommands
        command_results   = @($checkCommandResults)
        test_status       = $checkTestStatus
        blockers          = @($checkBlockers)
    }) | Out-Null
}

$allArtifacts = $allArtifactsList.ToArray()
$allCommands = $allCommandsList.ToArray()
$presence = Test-ArtifactPresence -WorkingTree $WorkingTree -Artifacts $allArtifacts
$commandResults = $allCommandResults.ToArray()

# Rolled-up test_status mirrors the per-check union.
$testStatus = "NOT_RUN"
if ($RunTests) {
    if (-not $anyCommandRan) {
        $testStatus = "NO_COMMAND_NAMED"
    } elseif ($anyCommandFailed) {
        $testStatus = "FAIL"
    } else {
        $testStatus = "PASS"
    }
}

# A final acceptance run must execute at least one command. Artifact presence is
# evidence, but it is not a test and cannot satisfy the four-axis PASS contract.
if ($RunTests -and $testStatus -eq "NO_COMMAND_NAMED") {
    $msg = "roadmap names no executable verification command across any check for $mid"
    if (-not $topBlockers.Contains($msg)) { $topBlockers.Add($msg) | Out-Null }
}

$repoRoot = Resolve-SkillRepoRoot
. (Join-Path $repoRoot 'skills/dt-roadmap/scripts/design-coverage.ps1')
. (Join-Path $PSScriptRoot 'external-api-contract.ps1')
$apiContract = Test-ExternalApiContracts -RoadmapPath $RoadmapPath -Text $roadmapText -MilestoneId $mid -WorkingTree $WorkingTree -RunTests $RunTests.IsPresent -TimeoutMs $CommandTimeoutMs
foreach ($b in $apiContract.blockers) { $topBlockers.Add($b) }
$commandResults = @($commandResults) + @($apiContract.command_results)
if (@($apiContract.command_results | Where-Object { $_.exit_code -ne 0 }).Count) { $testStatus = 'FAIL' }
. (Join-Path $PSScriptRoot 'check-moved-path-consumers.ps1')
try {
    # A builder's start_commit is the milestone boundary even after it commits.
    # Inspect-only callers without a boundary retain artifact-only behavior.
    $baseSources = @(if ($BuilderReportPath) { [IO.Path]::GetFullPath($BuilderReportPath) + '.provenance.json' }; $ProvenancePath)
    foreach ($source in $baseSources) {
        if ($BaseRef) { break }
        if (-not $source -or -not (Test-Path -LiteralPath $source)) { continue }
        $baseIdentity = Get-Content -LiteralPath $source -Raw | ConvertFrom-Json
        if ($baseIdentity.PSObject.Properties['write_mode'] -and $baseIdentity.write_mode) { $WriteMode = $true }
        if ($baseIdentity.PSObject.Properties['start_commit'] -and -not [string]::IsNullOrWhiteSpace([string]$baseIdentity.start_commit)) { $BaseRef = [string]$baseIdentity.start_commit }
    }
    if (-not $SkipMovedPathCheck -and ($BaseRef -or ($RunTests -and $WriteMode))) {
        foreach ($hit in @(Test-MovedPathConsumers -WorkingTree $WorkingTree -BaseRef $BaseRef -ExcludePaths $MovedPathExclude)) { $topBlockers.Add($hit) }
    }
} catch { $topBlockers.Add("moved-path check failed: $($_.Exception.Message)") }
$blockers = $topBlockers.ToArray()

$accepted = $RunTests -and ($blockers.Count -eq 0) -and ($presence.missing.Count -eq 0) -and ($testStatus -eq "PASS")
$status = if (-not $RunTests) { "INSPECT_ONLY" } elseif ($accepted) { "PASS" } else { "BLOCKED" }

if ($BuilderReportPath) {
    $builderProvenance = [IO.Path]::GetFullPath($BuilderReportPath) + '.provenance.json'
    if ($ProvenancePath -and (Test-Path -LiteralPath $builderProvenance) -and (Test-Path -LiteralPath $ProvenancePath) -and [IO.Path]::GetFullPath($ProvenancePath) -cne $builderProvenance) { throw 'DISPATCH_ACCEPTANCE_PATH_MISMATCH' }
    # Explicit fallback provenance may supply a base commit, never the report's identity.
    if ($RunTests -or $ProvenancePath -or (Test-Path -LiteralPath $builderProvenance)) { $ProvenancePath = $builderProvenance }
}
if ($ProvenancePath) {
    $identity = Get-Content -LiteralPath $ProvenancePath -Raw | ConvertFrom-Json -Depth 40 -DateKind String
    $evidenceId = if ($identity.PSObject.Properties['dispatch_id']) { [string]$identity.dispatch_id } else { $null }
    if ($DispatchId -and $DispatchId -cne $evidenceId) { throw 'DISPATCH_ACCEPTANCE_ID_MISMATCH' }
    $DispatchId = $evidenceId
}
if ($DispatchId -or $ProvenancePath) {
    if (-not $DispatchId -or -not $ProvenancePath) { throw 'DISPATCH_ACCEPTANCE_ID_REQUIRED' }
    if ($RunTests) {
        . (Join-Path $repoRoot 'scripts/model-router/dispatch-evidence.ps1')
        Set-RouterDispatchAcceptance -ProvenancePath $ProvenancePath -DispatchId $DispatchId -Accepted $accepted
    }
}
$result = [pscustomobject]@{
    dispatch_id               = $(if ($DispatchId) { $DispatchId } else { $null })
    provenance_path           = $(if ($ProvenancePath) { $ProvenancePath } else { $null })
    independent_acceptance    = $(if ($RunTests -and $DispatchId) { $accepted } else { $null })
    milestone_id              = $mid
    acceptance_checks_text    = $acceptanceText
    verification_check_text   = ($procedureTexts -join "`n---`n")
    verification_checks       = $verificationChecks.ToArray()
    artifacts_named           = $allArtifacts
    artifacts_present         = $presence.present
    artifacts_missing         = $presence.missing
    commands_named            = $allCommands
    command_results           = $commandResults
    test_status               = $testStatus
    implemented_hint          = $false  # final ledger derives this from persisted milestone commit evidence
    tested                    = ($testStatus -eq "PASS")
    accepted                  = $accepted
    status                    = $status
    blockers                  = @($blockers)
    api_contract_residuals    = @($apiContract.residuals)
}

if ($Json) {
    $result | ConvertTo-Json -Depth 12
}
else {
    Write-Output ("Milestone {0}: {1}" -f $result.milestone_id, $result.status)
    Write-Output ("  Verification checks: {0}" -f $result.verification_checks.Count)
    foreach ($vc in $result.verification_checks) {
        Write-Output ("  - {0} [{1}]" -f $vc.check_id, $vc.test_status)
        foreach ($r in $vc.command_results) {
            Write-Output ("      [exit={0}] {1}" -f $r.exit_code, $r.command)
            if ($r.baseline.identical_failure) { Write-Output ("      {0} Main commit: {1}" -f $r.baseline.note, $r.baseline.commit) }
        }
        foreach ($m in $vc.artifacts_missing) {
            Write-Output ("      missing: {0}" -f $m)
        }
    }
    if ($result.blockers.Count -gt 0) {
        Write-Output "  Blockers:"
        $result.blockers | ForEach-Object { Write-Output "    - $_" }
    }
}

if ($status -in @("PASS", "INSPECT_ONLY")) { exit 0 } else {
    [Console]::Error.WriteLine("ACCEPTANCE BLOCKED: $mid; see JSON blockers and command log paths.")
    exit 1
}
} finally {
    if ($baseline -and $baseline.available) { Remove-Item -LiteralPath $baseline.scratch -Recurse -Force }
}
