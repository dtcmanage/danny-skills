[CmdletBinding()]
param(
    [string]$ProjectPath, [string]$Category, [string]$PromptPath, [string]$OutputPath,
    [string]$SelectionReason, [string]$Model, [string]$FrontierRequest, [switch]$ByNameRequest,
    [ValidateSet('codex','claude')][string]$Lane,
    [ValidateSet('standard','hard')][string]$Difficulty = 'standard', [string]$DifficultyReason,
    [string]$RetryAtHardFrom, [string]$EscalateFrom, [switch]$Protected,
    [switch]$ReadOnly, [switch]$AdHoc, [switch]$Scrutiny, [switch]$SingleDispatch,
    [switch]$ReadExtract,
    [ValidateRange(1,128)][int]$ReadMaxToolCalls = 24,
    [ValidateRange(1,64)][int]$ReadMaxTurns = 16,
    [ValidateRange(256,1000000)][int]$ReadMaxInputTokens = 750000,
    [ValidateRange(100,540000)][int]$ReadMaxMs = 300000,
    [int]$Attempt = 1, [string]$ApprovalOperation, [string]$RunFolder,
    [string]$LogicalTaskId, [string]$PriorDispatchId,
    [int]$TimeoutMs, [switch]$AllowOutputInProject, [switch]$Live, [switch]$Json,
    [string]$GateLog, [ValidateSet('quick','full')][string]$GateKind, [string]$GateSha,
    [string]$GateCommand, [switch]$NotGateRun
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'resolve-model.ps1')
. (Join-Path $PSScriptRoot 'dispatch-evidence.ps1')
. (Join-Path $PSScriptRoot 'dispatch-signal-guard.ps1')
. (Join-Path $PSScriptRoot 'gate-acceptance.ps1')
. (Join-Path $PSScriptRoot '../worker-interrupts.ps1')

function Assert-RouterGateDeclaration {
    # A prompt that runs a gate must be dispatched with -GateLog, so acceptance comes
    # from the gate's own markers rather than the worker's report (AI-179).
    param([hashtable]$Options)
    if ($Options['GateLog'] -or $Options['NotGateRun']) { return }
    if (-not $Options['PromptPath'] -or -not (Test-Path -LiteralPath $Options['PromptPath'] -PathType Leaf)) { return }
    if (Test-GatePromptInvocation ([IO.File]::ReadAllText($Options['PromptPath']))) {
        throw 'DISPATCH_GATE_UNDECLARED: the prompt runs a release gate; pass -GateLog <log path> so the router accepts the gate only on its own markers (or -NotGateRun if it does not run one).'
    }
}

function Resolve-RouterGateOptions {
    param([hashtable]$Options)
    if (-not $Options['GateLog']) { return $null }
    if ($Options['NotGateRun']) { throw 'DISPATCH_GATE_CONFLICT: -GateLog and -NotGateRun are mutually exclusive.' }
    $sha = [string]$Options['GateSha']
    if ($sha -and $sha -notmatch '^[0-9a-f]{40}$') { throw 'DISPATCH_GATE_SHA_INVALID: -GateSha must be a 40-hex commit.' }
    $promptText = [IO.File]::ReadAllText($Options['PromptPath'])
    $kind = if ($Options['GateKind']) { [string]$Options['GateKind'] } else { Get-GatePromptKind $promptText }
    $command = if ($Options['GateCommand']) { [string]$Options['GateCommand'] } else { Get-GatePromptCommand $promptText }
    [pscustomobject]@{
        log = [IO.Path]::GetFullPath([string]$Options['GateLog']); kind = $kind; sha = $(if ($sha) { $sha } else { $null })
        command = $command; runner = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'run-gate.sh')); prompt_text = $promptText
    }
}

function Get-RouterInterruptScanPath {
    param([object]$Row)
    switch ([string](Get-DispatchValue $Row 'lane')) {
        'codex' { return [string](Get-DispatchValue $Row 'rollout_path') }
        'claude' {
            $transcript = Find-ClaudeWorkerTranscript -SessionId ([string](Get-DispatchValue $Row 'claude_session_id'))
            if ($transcript) { return $transcript }
            return [string](Get-DispatchValue $Row 'stream_log_path')
        }
    }
    return $null
}

function Add-RouterDispatchPostRunEvidence {
    # Interrupt scan for every dispatch; gate acceptance when the dispatch declared one.
    # A gate verdict is terminal evidence: it is never retried or sent to a backup lane.
    param([string]$PostRunPath, [object]$PostRunContext, [object]$Gate)
    $row = Read-RouterDispatchEvidence -Path $PostRunPath
    $lane = [string](Get-DispatchValue $row 'lane')
    $postRunScan = if ($lane -in @('codex','claude')) { Find-WorkerInterrupt -Lane $lane -Path (Get-RouterInterruptScanPath $row) } else { [pscustomobject]@{scanned=$false; lane=$lane; path=$null; interrupts=@()} }
    $postRunVerdict = $null
    if ($Gate) {
        $notBefore = ([datetimeoffset]$PostRunContext.started_utc).UtcDateTime
        $postRunVerdict = Test-GateAcceptance -LogPath $Gate.log -Kind $Gate.kind -Sha $Gate.sha -NotBeforeUtc $notBefore -Interrupts @($postRunScan.interrupts)
        $postRunVerdict | Add-Member -Force -NotePropertyName interrupt_scan -NotePropertyValue ([bool]$postRunScan.scanned)
    }
    # This dispatch alone owns its provenance file here (the normal finish write in
    # dispatch-evidence.ps1 takes no lock either), so no outcomes lock is held: a held lock
    # must never block the verdict. The gate verdict is a deterministic acceptance producer,
    # so it records independent_acceptance in the same write instead of Set-RouterDispatchAcceptance.
    $postRunRow = Read-RouterDispatchEvidence -Path $PostRunPath
    if ((Get-DispatchValue $postRunRow 'dispatch_id') -cne $PostRunContext.dispatch_id) { throw 'DISPATCH_POSTRUN_ID_MISMATCH' }
    $postRunRow | Add-Member -Force -NotePropertyName worker_interrupts -NotePropertyValue @($postRunScan.interrupts)
    $postRunRow | Add-Member -Force -NotePropertyName interrupt_scan -NotePropertyValue ([bool]$postRunScan.scanned)
    $postRunRow | Add-Member -Force -NotePropertyName interrupt_scan_path -NotePropertyValue $postRunScan.path
    $postRunWarnings = @(Get-DispatchValue $postRunRow 'warnings' | Where-Object { $_ })
    if (@($postRunScan.interrupts).Count -gt 0 -and 'WORKER_SENT_INTERRUPT' -notin $postRunWarnings) { $postRunWarnings += 'WORKER_SENT_INTERRUPT' }
    $postRunRow | Add-Member -Force -NotePropertyName warnings -NotePropertyValue @($postRunWarnings)
    if ($postRunVerdict) {
        $postRunRow | Add-Member -Force -NotePropertyName gate_acceptance -NotePropertyValue $postRunVerdict
        if (Get-DispatchValue $postRunRow 'finished_utc') {
            $postRunRow | Add-Member -Force -NotePropertyName independent_acceptance -NotePropertyValue ([bool]$postRunVerdict.pass)
            $postRunRow | Add-Member -Force -NotePropertyName accepted_at_utc -NotePropertyValue ([datetimeoffset]::UtcNow.ToString('o'))
        }
        if (-not $postRunVerdict.pass) {
            $postRunRow | Add-Member -Force -NotePropertyName pass -NotePropertyValue $false
            if (-not (Get-DispatchValue $postRunRow 'failure_category')) {
                $postRunRow | Add-Member -Force -NotePropertyName failure_category -NotePropertyValue 'acceptance'
                $postRunRow | Add-Member -Force -NotePropertyName termination_reason -NotePropertyValue (Invoke-SecretRedaction -Text ('GATE_ACCEPTANCE_FAILED: ' + (@($postRunVerdict.reasons) -join '; ')))
            }
        }
    }
    Write-RouterEvidenceJson -Path $PostRunPath -Record $postRunRow
    # One more ledger row only when it carries something new (a gate verdict or an interrupt).
    if (($postRunVerdict -or @($postRunScan.interrupts).Count -gt 0) -and -not (Get-DispatchValue $PostRunContext 'preflight')) { Sync-RouterDispatchOutcome -ProvenancePath $PostRunPath }
    if ($postRunVerdict) {
        $line = Format-GateAcceptanceLine $postRunVerdict
        if ($Json) { [Console]::Error.WriteLine($line) } else { [Console]::Out.WriteLine($line) }
    }
    return (Read-RouterDispatchEvidence -Path $PostRunPath)
}

function New-RouterWrapperInvoker {
    param([string]$WrapperDirectory = (Join-Path $PSScriptRoot '../../skills/dt-build/scripts'))
    { param($Vendor,$Arguments)
        $scriptPath = Join-Path $WrapperDirectory "invoke-$Vendor-chunk.ps1"
        $laneArguments = $Arguments.Clone()
        if ($Vendor -ne 'codex') { $laneArguments.Remove('AllowOutputInProject') }
        if ($env:DT_ROUTER_TEST_FAKE_CLI_ROOT) {
            $cli = Get-Command ($Vendor + '.ps1'), ($Vendor + '.cmd'), $Vendor, ($Vendor + '.exe') -ErrorAction SilentlyContinue | Where-Object { $_.CommandType -in @('Application','ExternalScript') } | Select-Object -First 1
            Assert-RouterTestCliPath -Path $cli.Source
        }
        & $scriptPath @laneArguments | Out-Null
    }.GetNewClosure()
}

function Invoke-RouterDispatch {
    param([hashtable]$Options, [scriptblock]$WrapperInvoker)
    foreach ($field in @('ProjectPath','Category','PromptPath','OutputPath','SelectionReason')) {
        if (-not $Options[$field] -or [string]::IsNullOrWhiteSpace([string]$Options[$field])) { throw "DISPATCH_REQUIRED: $field" }
    }
    if ($Options['SelectionReason'] -match '[\r\n]' -or $Options['SelectionReason'].Length -gt 240) { throw 'DISPATCH_SELECTION_REASON_INVALID' }
    if ([string]$Options['Model'] -match '^\s*(inherit|default|auto)\s*$') { throw 'DISPATCH_INHERITED_MODEL_REFUSED' }
    $byName = @{ByNameRequest=[bool]$Options['ByNameRequest']; SelectionReason=$Options['SelectionReason']}
    $byNameQuote = $null
    if ($Options['ByNameRequest']) {
        if (-not $Options['Model']) { throw 'BY_NAME_REQUEST_MODEL_REQUIRED' }
        Assert-RouterNamedModel -Model $Options['Model'] -RequestId $Options['FrontierRequest'] @byName
        $byNameQuote = Get-RouterByNameQuote -Model $Options['Model'] -SelectionReason $Options['SelectionReason']
    }
    if (-not (Test-Path -LiteralPath $Options['ProjectPath'] -PathType Container) -or -not (Test-Path -LiteralPath $Options['PromptPath'] -PathType Leaf)) { throw 'DISPATCH_PATH_NOT_FOUND' }
    Assert-RouterGateDeclaration -Options $Options
    $gate = Resolve-RouterGateOptions -Options $Options
    . (Join-Path $PSScriptRoot '../../skills/dt-build/scripts/worker-verification.ps1')
    if ($env:DT_JOB_DIR) {
        $jobRunFolder = Split-Path -Parent (Split-Path -Parent $env:DT_JOB_DIR)
        if ($Options['RunFolder'] -and [IO.Path]::GetFullPath($Options['RunFolder']) -ne [IO.Path]::GetFullPath($jobRunFolder)) { throw 'ATTEMPT_APPROVAL_REQUIRED: -RunFolder differs from the current dt-job run.' }
        $Options['RunFolder'] = $jobRunFolder
    }
    Assert-WorkerAttemptApproval -RequestedAttempt $(if ($Options['Attempt']) { $Options['Attempt'] } else { 1 }) -ApprovalName $Options['ApprovalOperation'] -ApprovalRunFolder $Options['RunFolder']
    $resolve = @{Category=$Options['Category']; ChatToStderr=$true; SendAlerts=(-not $Options['Scrutiny'])}
    foreach ($name in @('Lane','Protected','Difficulty','DifficultyReason','RetryAtHardFrom','EscalateFrom','FrontierRequest')) {
        if ($Options.ContainsKey($name)) { $resolve[$name] = $Options[$name] }
    }
    # Explicit overrides still pass through the roster and its approvals. A lane
    # constraint selects the matching approved slot; it never inherits host effort.
    if ($Options['Model']) {
        Assert-RouterNamedModel -Model $Options['Model'] -RequestId $Options['FrontierRequest'] @byName
        $named = Get-RouterNamedModel $Options['Model']
        if ($named) {
            if ($Options['Lane'] -and $Options['Lane'] -ne $named.vendor) { throw 'DISPATCH_MODEL_LANE_MISMATCH' }
            $resolve.Lane = $named.vendor
            $Options['Model'] = $named.model
        }
    }
    if ($env:DT_BUILD_RUN_PIN_VENDOR) { $resolve.Lane = $env:DT_BUILD_RUN_PIN_VENDOR }
    $pick = Resolve-RouterModel @resolve
    $gatePromptRoot = $null
    try {
    $requested = if ($Options['Model']) { $Options['Model'] } else { $pick.model }
    $context = New-RouterDispatchContext -PromptPath $Options['PromptPath'] -AdHoc:([bool]$Options['AdHoc']) -Project $Options['ProjectPath'] -Category $Options['Category'] -Attempt $(if ($Options['Attempt']) {$Options['Attempt']} else {1}) -LogicalTaskId $Options['LogicalTaskId'] -PriorDispatchId $Options['PriorDispatchId'] -RequestedModel $requested -OverrideReason $(if ($Options['Model']) {$Options['SelectionReason']}) -ByNameQuote $byNameQuote
    $path = [IO.Path]::GetFullPath($Options['OutputPath']) + '.provenance.json'
    $initial = [pscustomobject]@{resolved_model=$pick.model; lane=$pick.vendor; effort=$pick.effort; difficulty=(Get-DispatchValue $pick 'difficulty'); job=(Get-DispatchValue $pick 'job'); selection_reason=$Options['SelectionReason']}
    Write-RouterDispatchEvidence -Path $path -Record $initial -Context $context -Phase started
    Set-DispatchSignalEvidencePath -Path $path
    if ($pick.status -ne 'ok') {
        $initial | Add-Member -NotePropertyName router_status -NotePropertyValue 'wait'
        $initial | Add-Member -NotePropertyName router_reason -NotePropertyValue $pick.reason
        $initial | Add-Member -NotePropertyName termination_reason -NotePropertyValue "ROUTER_WAIT: $($pick.reason)"
        $initial | Add-Member -NotePropertyName failure_category -NotePropertyValue 'environment' -Force
        Write-RouterDispatchEvidence -Path $path -Record $initial -Context $context -Phase wait
            throw "ROUTER_WAIT: $($pick.reason)"
    }
    if ($Options['Category'] -eq 'image-generation') {
        $initial | Add-Member -NotePropertyName failure_category -NotePropertyValue 'tooling' -Force
        $initial | Add-Member -NotePropertyName termination_reason -NotePropertyValue 'IMAGE_GENERATION_FIXED_PATH: use skills/dt-image-gen/scripts/gen-image.sh through dt-image-gen.'
        Write-RouterDispatchEvidence -Path $path -Record $initial -Context $context -ExitCode 1
            throw $initial.termination_reason
    }
    $adapter = @{}
    foreach ($name in @('ProjectPath','Category','PromptPath','OutputPath','SelectionReason','Model','Protected','ReadOnly','AdHoc','Scrutiny','SingleDispatch','Attempt','ApprovalOperation','RunFolder','FrontierRequest','ByNameRequest','TimeoutMs','Difficulty','DifficultyReason','RetryAtHardFrom','EscalateFrom','AllowOutputInProject')) {
        if ($Options.ContainsKey($name)) { $adapter[$name] = $Options[$name] }
    }
    foreach ($name in @('ReadExtract','ReadMaxToolCalls','ReadMaxTurns','ReadMaxInputTokens','ReadMaxMs')) {
        if ($Options.ContainsKey($name)) { $adapter[$name] = $Options[$name] }
    }
    if ($gate) {
        # The caller's prompt file is never edited; the worker gets a copy with the runner block.
        $gatePromptRoot = Join-Path ([IO.Path]::GetTempPath()) ('dispatch-gate-' + $context.dispatch_id)
        [void][IO.Directory]::CreateDirectory($gatePromptRoot)
        $gatePrompt = Join-Path $gatePromptRoot ([IO.Path]::GetFileName($Options['PromptPath']))
        [IO.File]::WriteAllText($gatePrompt, $gate.prompt_text.TrimEnd() + "`n" + (Get-GateWorkerInstruction -GateLog $gate.log -RunnerPath $gate.runner -GateCommand $gate.command), [Text.UTF8Encoding]::new($false))
        $adapter.PromptPath = $gatePrompt
    }
    $frontierPick = Assert-RouterDispatchPick -Resolution $pick -Model $Options['Model'] -RequestId $Options['FrontierRequest'] @byName
    if ($frontierPick) { $adapter.SingleDispatch = $true }
    $adapter.Effort = $pick.effort; $adapter.RouterResolution = $pick; $adapter.DispatchContext = $context; $adapter.Json = $true
    $vendor = $pick.vendor
    if (-not $WrapperInvoker) {
        if (-not $Options['Live']) { throw 'DISPATCH_LIVE_REQUIRED: model calls require -Live' }
        $WrapperInvoker = New-RouterWrapperInvoker
    }
    # Refusals before a wrapper's try/finally are still terminal dispatch evidence.
    $invokeAdapter = {
        param($Vendor, $Arguments)
        $receipt = Get-DispatchSignalReceipt
        if ($receipt) {
            $null = Set-DispatchTerminatedEvidence -Path $path -Receipt $receipt
            return
        }
        $beforeInvocation = [IO.File]::ReadAllText($path)
        try { & $WrapperInvoker $Vendor $Arguments }
        catch {
            if ($_.Exception.Message -like 'ROUTER_TEST_FAKE_CLI_REQUIRED*') { throw }
            $failure = Read-RouterDispatchEvidence -Path $path
            $message = Invoke-SecretRedaction -Text $_.Exception.Message
            if (-not (Get-DispatchValue $failure 'finished_utc') -or [IO.File]::ReadAllText($path) -ceq $beforeInvocation) {
                $failure | Add-Member -Force -NotePropertyName fallback_reason -NotePropertyValue $context.fallback_reason
                $failure | Add-Member -Force -NotePropertyName failure_category -NotePropertyValue 'tooling'
                $failure | Add-Member -Force -NotePropertyName termination_reason -NotePropertyValue $message
                Write-RouterDispatchEvidence -Path $path -Record $failure -Context $context -ExitCode 1
            }
            [Console]::Error.WriteLine($message)
        }
    }
    & $invokeAdapter $vendor $adapter
    $row = Read-RouterDispatchEvidence -Path $path
    $receipt = Get-DispatchSignalReceipt
    if ($receipt) { $row = Set-DispatchTerminatedEvidence -Path $path -Receipt $receipt }
    if (Test-DispatchIntentionalStop $row) {
        if ($Json) { $row | ConvertTo-Json -Depth 40 } else { $row }
        return
    }
    $backup = Get-DispatchValue $row 'backup_pick'
    if ($backup -and $backup.status -eq 'ok' -and -not $Options['ReadExtract'] -and -not $Options['Lane'] -and -not $Options['SingleDispatch'] -and -not $frontierPick -and -not $env:DT_BUILD_RUN_PIN_VENDOR) {
        $context.fallback_reason = Get-DispatchValue $row 'failure_category'
        if (-not $context.fallback_reason) { $context.fallback_reason = 'wrapper backup choice' }
        $adapter.RouterResolution = $backup; $adapter.Effort = $backup.effort
        $adapter.Remove('Model')
        & $invokeAdapter $backup.vendor $adapter
        $row = Read-RouterDispatchEvidence -Path $path
    }
    if ($backup -and $Options['Lane'] -and $backup.vendor -ne $Options['Lane']) {
        $row | Add-Member -Force -NotePropertyName fallback_refusal -NotePropertyValue 'Explicit -Lane prevents cross-lane fallback.'
        Write-RouterDispatchEvidence -Path $path -Record $row -Context $context -ExitCode 1 -ActualModel $row.actual_model -Usage $row.usage
    }
    $row = Add-RouterDispatchPostRunEvidence -PostRunPath $path -PostRunContext $context -Gate $gate
    if ((Get-DispatchValue $row 'failure_category') -and (Get-DispatchValue $row 'termination_reason')) { [Console]::Error.WriteLine($row.termination_reason) }
    if ($Json) { $row | ConvertTo-Json -Depth 40 } else { $row }
    } finally {
        Undo-RouterFrontierReservation -Resolution $pick
        if ($gatePromptRoot -and [IO.Directory]::Exists($gatePromptRoot)) { Remove-Item -LiteralPath $gatePromptRoot -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    if (-not $Live) { throw 'DISPATCH_LIVE_REQUIRED: model calls require -Live' }
    $options = @{}; foreach ($key in $PSBoundParameters.Keys) { $options[$key] = $PSBoundParameters[$key] }
    # Refuse an undeclared gate run before anything launches.
    try { Assert-RouterGateDeclaration -Options $options }
    catch { [Console]::Error.WriteLine($_.Exception.Message); exit 2 }
    # Wrappers observe this receipt while waiting and stop their owned worker.
    $null = Register-DispatchSignalGuard
    if ($IsLinux -and -not $env:DT_DISPATCH_DURABLE_CHILD) {
        . (Join-Path $PSScriptRoot 'dispatch-durable.ps1')
        $exitCode = Invoke-DurableDispatch -Options $options
        exit $exitCode
    }
    Remove-Item Env:DT_DISPATCH_DURABLE_CHILD -ErrorAction SilentlyContinue
    $provenancePath = [IO.Path]::GetFullPath($OutputPath) + '.provenance.json'
    try { $row = Invoke-RouterDispatch -Options $options }
    finally {
        # PowerShell also handles SIGINT by cancelling the active pipeline.
        # Its finally blocks still run; normal statements after invocation may not.
        $receipt = Get-DispatchSignalReceipt
        if ($receipt) {
            $null = Set-DispatchTerminatedEvidence -Path $provenancePath -Receipt $receipt
            # SIGINT cancels the enclosing host pipeline too. A script-scoped
            # exit can be swallowed by that cancellation (pwsh then returns 0).
            # All wrapper/router finally blocks have completed at this point.
            if ($receipt.signal -eq 'SIGINT') { [Environment]::Exit(130) }
            exit 1
        }
    }
    $receipt = Get-DispatchSignalReceipt
    if ($receipt) {
        $stamped = Set-DispatchTerminatedEvidence -Path $provenancePath -Receipt $receipt
        if ($stamped) { $row = $stamped }
    }
    # The caller may be gone after a SIGTERM; a closed stdout must not lose the stamped evidence.
    try { $row } catch { }
    # Preserve execution failure separately from worker report/acceptance failure.
    $evidence = Read-RouterDispatchEvidence -Path $provenancePath
    if ($evidence.execution_result -ne 'success' -or (Get-DispatchValue $evidence 'failure_category') -or (Get-DispatchValue $evidence 'pass') -eq $false) { exit 1 }
    exit 0
}
