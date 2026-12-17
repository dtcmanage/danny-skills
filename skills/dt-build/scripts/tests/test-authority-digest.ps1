#Requires -Version 7.0
# Fixtures only: no Python, grader, vendor or model processes.
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../../../../scripts/lib/runtime-test-admission.ps1')
Enter-RuntimeTestSuite
$ErrorActionPreference = 'Stop'
$script:passed = 0
function Assert-True([bool]$Value, [string]$Message) {
    if (-not $Value) { throw "ASSERT_FAIL: $Message" }
    $script:passed++; Write-Output "PASS: $Message"
}
$scripts = Split-Path -Parent $PSScriptRoot
$root = Join-Path ([IO.Path]::GetTempPath()) ('authority-fixture-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
# pwsh on Linux wraps a child's error message at 80 columns and colours it; unwrap so substring checks
# see the message as one line on every host.
function ConvertTo-PlainChildText([object[]]$Raw) {
    $text = (@($Raw | ForEach-Object { "$_" }) -join "`n") -replace '\x1b\[[0-9;?]*[A-Za-z]', ''
    return [regex]::Replace($text, '\n {2,}\| (?=\S)', ' ')
}
function Write-Text([string]$Path, [string]$Text) { [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false)) }
function Invoke-Fixture([string]$Script, [string[]]$Extra = @()) {
    $raw = & pwsh -NoProfile -File (Join-Path $scripts $Script) -RunFolder $root -BuildStatePath (Join-Path $root '_build-state.md') @Extra 2>&1
    return [pscustomobject]@{ code = $LASTEXITCODE; text = (ConvertTo-PlainChildText $raw) }
}
function Pin-Manifest($Manifest) {
    Write-Text (Join-Path $root 'authority-digest.json') ($Manifest | ConvertTo-Json -Depth 8)
    Write-Text (Join-Path $root 'authority-digest.json.sha256') (Get-FileHash (Join-Path $root 'authority-digest.json')).Hash.ToLowerInvariant()
}
$operatorEnvironment = @{}
foreach ($identity in @('DT_JOB_ID', 'DT_BUILD_COORDINATOR_ID')) {
    $operatorEnvironment[$identity] = [Environment]::GetEnvironmentVariable($identity)
    [Environment]::SetEnvironmentVariable($identity, $null, 'Process')
}
try {
    $old = Join-Path $root 'old boundary.md'
    $current = Join-Path $root 'current-boundary.md'
    $approval = Join-Path $root 'approval.md'
    $checkpoint = Join-Path $root '_build-state.md'
    Write-Text $old "# Inherited boundary`nScope: fixtures only; never deploy.`nHistorical detail."
    Write-Text $approval 'Approved: fixture changes only. No production writes.'
    New-Item -ItemType Directory -Path (Join-Path $root 'approvals') | Out-Null
    Write-Text (Join-Path $root 'approvals/r3b3.md') 'Approved: source-only recovery. Never deploy.'
    Write-Text $current "# Current boundary`nOnly source changes. Approval: ``approval.md```nRead original: approvals/r3b3.md."
    Write-Text $checkpoint "run_status: runnable`nInherited: ``old boundary.md```nCurrent boundary: [current](current-boundary.md)"
    Write-Text (Join-Path $root 'approvals.json') '{"approvals":[{"source":"approval.md"}]}'
    $built = Invoke-Fixture 'build-authority-digest.ps1'
    Assert-True ($built.code -eq 0) 'deterministic build verifies its published pair'
    $verified = Invoke-Fixture 'verify-authority-digest.ps1'
    $result = $verified.text | ConvertFrom-Json
    Assert-True ($result.mode -eq 'originals' -and $result.verified) 'small authority set retains full-original bootstrap'
    $preferred = (Invoke-Fixture 'verify-authority-digest.ps1' @('-PreferDigest')).text | ConvertFrom-Json
    Assert-True ($preferred.mode -eq 'digest' -and $preferred.verified -and ($preferred.mandatory_paths -join '|') -eq ($result.mandatory_paths -join '|')) 'managed digest preference keeps every mandatory authorization read'
    $readPreferred = Invoke-Fixture 'read-authority-digest.ps1' @('-PreferDigest')
    Assert-True ($readPreferred.code -eq 0 -and $readPreferred.text.Contains('# Authority digest')) 'preferred digest reader verifies and emits full navigation digest'
    $manifest = Get-Content (Join-Path $root 'authority-digest.json') -Raw | ConvertFrom-Json
    Assert-True (@($manifest.originals).Count -eq 5 -and @($manifest.originals | Where-Object { $_.path -eq $approval }).Count -eq 1 -and @($manifest.originals | Where-Object { $_.path -eq (Join-Path $root 'approvals/r3b3.md') }).Count -eq 1) 'recursive boundary references, bare relative approval paths and complete approvals are covered once'
    Assert-True ($result.mandatory_paths -contains $current -and $result.mandatory_paths -contains $approval -and $result.mandatory_paths -contains $checkpoint) 'current boundary, approvals and checkpoint always remain full reads'
    # AI-8: awaiting prose can contain path-like text that the filesystem cannot probe.
    $approvalsPath = Join-Path $root 'approvals.json'
    $savedApprovals = [IO.File]::ReadAllText($approvalsPath)
    $overlongCandidates = @(
        (('x' * 300) + '/original.md'),
        (('segment/' * 600) + 'original.md')
    )
    Write-Text $approvalsPath (@{ approvals = @(@{ source = 'approval.md' }); awaiting = @{ message = ('Review ' + ($overlongCandidates -join ' and ') + ' before answering.') } } | ConvertTo-Json -Depth 5)
    $longBuilt = Invoke-Fixture 'build-authority-digest.ps1'
    Assert-True ($longBuilt.code -eq 0) "awaiting message with overlong path candidates builds ($($longBuilt.text))"
    $longVerified = Invoke-Fixture 'verify-authority-digest.ps1'
    Assert-True ($longVerified.code -eq 0 -and ($longVerified.text | ConvertFrom-Json).verified) 'awaiting message with overlong path candidates verifies'
    $longManifest = Get-Content (Join-Path $root 'authority-digest.json') -Raw | ConvertFrom-Json
    foreach ($candidate in $overlongCandidates) {
        $unresolved = @($longManifest.diagnostics | Where-Object { $_.source -eq $approvalsPath -and $_.candidate -ceq $candidate -and $null -eq $_.resolved -and $_.reason -eq 'non_authority_reference' -and -not $_.required })
        Assert-True ($unresolved.Count -eq 1) 'overlong awaiting candidate is unresolved and not required'
    }
    Assert-True (@($longManifest.originals | Where-Object path -eq $approval).Count -eq 1) 'valid approval still resolves alongside overlong prose'
    Remove-Item -LiteralPath $approval
    $longMissing = Invoke-Fixture 'build-authority-digest.ps1'
    Assert-True ($longMissing.code -ne 0 -and $longMissing.text.Contains('AUTHORITY_MISSING:') -and $longMissing.text.Contains('approval.md')) 'missing required approval still fails closed alongside overlong prose'
    Write-Text $approval 'Approved: fixture changes only. No production writes.'
    Write-Text $approvalsPath $savedApprovals
    Assert-True ((Invoke-Fixture 'build-authority-digest.ps1').code -eq 0) 'restored approval fixture builds'
    Assert-True (@($manifest.originals | Where-Object { $_.sha256.Length -ne 64 -or $_.bytes -le 0 -or -not $_.kind -or -not $_.extract }).Count -eq 0) 'every original has a hash, byte size, kind and mechanical extract'
    $digestPath = Join-Path $root 'authority-digest.json'
    $beforeEvidence = (Get-FileHash $digestPath).Hash
    $raw = & pwsh -NoProfile -File (Join-Path $scripts 'dt-job.ps1') note -RunFolder $root -Evidence -Message 'Observed fixture completion.' -Json
    Assert-True ($LASTEXITCODE -eq 0) 'operator adds an evidence note after digest build'
    Assert-True ((Invoke-Fixture 'verify-authority-digest.ps1').code -eq 0 -and (Get-FileHash $digestPath).Hash -eq $beforeEvidence) 'evidence add preserves verification and byte-identical digest JSON'
    [IO.File]::AppendAllText($checkpoint, "`nEvidence: ``evidence-notes.json``")
    Assert-True ((Invoke-Fixture 'build-authority-digest.ps1').code -eq 0) 'checkpoint literal evidence locator builds'
    $withEvidence = Get-Content $digestPath -Raw | ConvertFrom-Json
    Assert-True (@($withEvidence.originals | Where-Object { (Split-Path -Leaf $_.path) -ieq 'evidence-notes.json' }).Count -eq 0 -and @($withEvidence.diagnostics | Where-Object { $_.reason -eq 'evidence_only' -and -not $_.required }).Count -eq 1) 'literal evidence file is excluded with evidence_only diagnostic'
    $beforeEvidence = (Get-FileHash $digestPath).Hash
    Write-Text (Join-Path $root 'evidence-notes.json') '{"notes":[{"id":"e-002","text":"Changed observation."}]}'
    Assert-True ((Invoke-Fixture 'verify-authority-digest.ps1').code -eq 0 -and (Get-FileHash $digestPath).Hash -eq $beforeEvidence) 'named evidence changes never invalidate or rewrite digest'
    Assert-True ((Invoke-Fixture 'build-authority-digest.ps1').code -eq 0 -and (Get-FileHash $digestPath).Hash -eq $beforeEvidence) 'rebuilding after evidence changes publishes byte-identical JSON'
    $savedCurrent = [IO.File]::ReadAllText($current)
    Write-Text $current ($savedCurrent + "`nEvidence boundary locator: ``EVIDENCE-NOTES.json``")
    Assert-True ((Invoke-Fixture 'build-authority-digest.ps1').code -eq 0) 'boundary literal evidence locator is informational'
    $boundaryEvidence = Get-Content $digestPath -Raw | ConvertFrom-Json
    Assert-True (@($boundaryEvidence.originals | Where-Object { (Split-Path -Leaf $_.path) -ieq 'evidence-notes.json' }).Count -eq 0 -and @($boundaryEvidence.diagnostics | Where-Object reason -eq 'evidence_only').Count -eq 2) 'boundary discovery excludes case-insensitive evidence leaf without reading its data'
    Write-Text $current $savedCurrent
    Invoke-Fixture 'build-authority-digest.ps1' | Out-Null
    Remove-Item -LiteralPath (Join-Path $root 'evidence-notes.json')
    Assert-True ((Invoke-Fixture 'verify-authority-digest.ps1').code -eq 0) 'missing named evidence remains informational'
    $raw = & pwsh -NoProfile -File (Join-Path $scripts 'dt-job.ps1') note -RunFolder $root -Message 'Approved fixture changes only.' -Json
    Assert-True ($LASTEXITCODE -eq 0 -and (Invoke-Fixture 'verify-authority-digest.ps1').code -ne 0) 'normal operator note still changes pinned authority coverage'
    Assert-True ((Invoke-Fixture 'build-authority-digest.ps1').code -eq 0 -and (Get-FileHash $digestPath).Hash -ne $beforeEvidence) 'normal operator note changes rebuilt digest JSON'
    $raw = & pwsh -NoProfile -File (Join-Path $scripts 'dt-job.ps1') note -RunFolder $root -Message 'Only fixture scope.' -Json
    Assert-True ((Invoke-Fixture 'verify-authority-digest.ps1').text.Contains('AUTHORITY_ORIGINAL_HASH')) 'editing existing normal notes still invalidates pinned hash'
    Remove-Item -LiteralPath (Join-Path $root 'operator-notes.json')
    Write-Text $checkpoint (([IO.File]::ReadAllText($checkpoint)).Replace("`nEvidence: ``evidence-notes.json``", ''))
    Invoke-Fixture 'build-authority-digest.ps1' | Out-Null
    $source = Invoke-Fixture 'read-authority-original.ps1' @('-Path', $old)
    Assert-True ($source.code -eq 0 -and $source.text.Contains('Historical detail.')) 'action reader emits the complete original, including non-operative detail'
    Write-Text $checkpoint (([IO.File]::ReadAllText($checkpoint)).Replace('run_status: runnable', "run_status: awaiting_danny`nlast_consumed_event_seq: 7"))
    $ownedChanged = Invoke-Fixture 'verify-authority-digest.ps1'
    Assert-True ($ownedChanged.code -eq 0) 'operator resume and cursor changes leave authority verification intact'
    [IO.File]::AppendAllText($checkpoint, "`nBoundary: production deploy permitted")
    $changedScope = Invoke-Fixture 'verify-authority-digest.ps1'
    Assert-True ($changedScope.code -ne 0 -and $changedScope.text.Contains('AUTHORITY_CHECKPOINT_HASH')) 'checkpoint authority changes still fail closed'
    Write-Text $checkpoint (([IO.File]::ReadAllText($checkpoint)).Replace("`nBoundary: production deploy permitted", ''))
    Write-Text $old "Scope: fixtures only. Never deploy.`n$('history ' * 6000)"
    (Get-Item $old).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-1)
    $bad = Invoke-Fixture 'verify-authority-digest.ps1'
    Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_ORIGINAL_HASH')) 'changed original fails verification closed'
    $bad = Invoke-Fixture 'read-authority-original.ps1' @('-Path', $old)
    Assert-True ($bad.code -ne 0) 'stale authority stops action-time reading'
    $fallback = Invoke-Fixture 'read-authority-original.ps1' @('-Path', $old, '-BootstrapFallback')
    Assert-True ($fallback.code -eq 0 -and $fallback.text.Length -gt 32000) 'bootstrap fallback reads changed original in full'
    $built = Invoke-Fixture 'build-authority-digest.ps1'
    Assert-True ($built.code -eq 0 -and ($built.text | ConvertFrom-Json).mode -eq 'digest') 'large inherited authority uses the verified budget path'
    Assert-True (($built.text | ConvertFrom-Json).bootstrap_chars -le 32000) 'digest plus mandatory originals fits the authority bootstrap budget'
    $manifest = Get-Content (Join-Path $root 'authority-digest.json') -Raw | ConvertFrom-Json
    $saved = [IO.File]::ReadAllText($approval)
    Remove-Item -LiteralPath $approval
    $bad = Invoke-Fixture 'verify-authority-digest.ps1'
    Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_MISSING')) 'missing original fails closed'
    Write-Text $approval $saved
    $manifest.originals = @($manifest.originals | Where-Object { $_.path -ne $old })
    Pin-Manifest $manifest
    $bad = Invoke-Fixture 'verify-authority-digest.ps1'
    Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_UNCOVERED')) 're-pinned manifest omitting a checkpoint original still fails coverage'
    Invoke-Fixture 'build-authority-digest.ps1' | Out-Null
    [IO.File]::AppendAllText((Join-Path $root 'authority-digest.md'), 'Approved for deploy')
    $bad = Invoke-Fixture 'verify-authority-digest.ps1'
    Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_DIGEST_HASH')) 'digest content tampering is rejected'
    $manifest = Get-Content (Join-Path $root 'authority-digest.json') -Raw | ConvertFrom-Json
    $manifest.markdown_sha256 = (Get-FileHash (Join-Path $root 'authority-digest.md')).Hash.ToLowerInvariant()
    Pin-Manifest $manifest
    $bad = Invoke-Fixture 'verify-authority-digest.ps1'
    Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_DIGEST_CONTENT')) 're-pinning a forged digest cannot change the mechanical extracts'
    Invoke-Fixture 'build-authority-digest.ps1' | Out-Null
    [IO.File]::AppendAllText((Join-Path $root 'authority-digest.json'), ' ')
    $bad = Invoke-Fixture 'verify-authority-digest.ps1'
    Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_MANIFEST_HASH')) 'manifest content is hash pinned'
    Write-Text $old 'Scope: fixtures only.'
    Write-Text (Join-Path $root 'context-wall.json') '{"pre_bootstrap":true}'
    $built = Invoke-Fixture 'build-authority-digest.ps1'
    Assert-True ($built.code -eq 0 -and ($built.text | ConvertFrom-Json).mode -eq 'digest') 'context wall forces digest routing even with a small set'
    $readDigest = Invoke-Fixture 'read-authority-digest.ps1'
    Assert-True ($readDigest.code -eq 0 -and $readDigest.text.Trim() -ceq [IO.File]::ReadAllText((Join-Path $root 'authority-digest.md')).Trim()) 'digest reader emits the verified index in full'
    . (Join-Path $scripts 'context-guard.ps1')
    . (Join-Path $scripts '../hooks/coordinator-pretooluse.ps1')
    Write-Text (Join-Path $root 'context-wall.json') (@{ coordinator_id = 'earlier'; reads = @(@{ path = $old; chars = 50000; reads = 1 }, @{ path = (Join-Path $root 'authority-digest.md'); chars = 50000; reads = 1 }) } | ConvertTo-Json -Depth 4)
    $coordinator = [pscustomobject]@{ run_folder = $root; coordinator_id = 'current' }
    $context = [pscustomobject]@{ state = 'ok'; deferred = $false; line = 'fixture' }
    foreach ($reader in @('read-authority-original.ps1', 'read-authority-digest.ps1')) {
        $pathArgument = if ($reader -eq 'read-authority-original.ps1') { " -Path '$old'" } else { '' }
        $inputRecord = [pscustomobject]@{ tool_name = 'PowerShell'; tool_input = [pscustomobject]@{ command = "pwsh -NoProfile -File '$scripts/$reader' -RunFolder '$root' -BuildStatePath '$checkpoint'$pathArgument" } }
        Assert-True ($null -eq (Get-HookDenyReason -HookInput $inputRecord -Coordinator $coordinator -Context $context)) "$reader remains allowed despite a prior authority wall"
        $context.state = 'rotate'
        Assert-True ($null -ne (Get-HookDenyReason -HookInput $inputRecord -Coordinator $coordinator -Context $context)) "$reader requires handoff at the hard wall"
        $context.state = 'ok'
    }
    Write-Text $current ('Only fixtures. ' * 4000)
    $soft = Invoke-Fixture 'build-authority-digest.ps1'
    $softResult = $soft.text | ConvertFrom-Json
    Assert-True ($soft.code -eq 0 -and $softResult.budget_state -eq 'over_target' -and $softResult.mode -eq 'digest') 'soft-over current authority proceeds with a visible JSON warning'
    Assert-True ([IO.File]::ReadAllText((Join-Path $root 'authority-digest.md')).Contains('WARNING: over_target')) 'soft-over Markdown header visibly warns and requires observed transcript confirmation'
    $softRead = Invoke-Fixture 'read-authority-original.ps1' @('-Path', $current)
    Assert-True ($softResult.mandatory_paths -contains $current -and $softRead.code -eq 0 -and $softRead.text.TrimEnd("`r", "`n") -ceq [IO.File]::ReadAllText($current)) 'soft-over never omits or truncates mandatory current authority'
    $manifest = Get-Content (Join-Path $root 'authority-digest.json') -Raw | ConvertFrom-Json
    Assert-True ($manifest.budget_chars -eq 32000 -and $manifest.ceiling_chars -eq 128000) 'manifest records both current budget constants'
    foreach ($field in @('budget_chars', 'ceiling_chars')) {
        $savedBudget = $manifest.$field
        $manifest.$field = $savedBudget + 1
        Pin-Manifest $manifest
        $bad = Invoke-Fixture 'verify-authority-digest.ps1'
        Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_MANIFEST_INVALID')) "verifier rejects repinned mismatching $field"
        $manifest.$field = $savedBudget
    }
    Pin-Manifest $manifest
    # Open M03: no accepted milestone or STOP; all receipts and restrictions stay live.
    $savedOpen = @{}
    foreach ($path in @($current, $checkpoint, (Join-Path $root 'approvals.json'))) { $savedOpen[$path] = [IO.File]::ReadAllText($path) }
    $receipts = @(1..47 | ForEach-Object { @{ operation = "m03-open-$_"; await_seq = $_; reason = ('Never deploy; preserve binding clause. ' * 24) } })
    Write-Text (Join-Path $root 'approvals.json') (@{ awaiting = @{ operation = 'm03-next'; seq = 1040 }; approvals = $receipts } | ConvertTo-Json -Depth 8)
    Write-Text $current ('Never bypass approval. ' * 1725)
    Write-Text (Join-Path $root 'operator-notes.json') (@{ notes = @(@{ text = ('Hold production writes. ' * 280) }) } | ConvertTo-Json -Depth 5)
    Write-Text (Join-Path $root 'build-state.md') ('Current milestone M03. ' * 345)
    $open = Invoke-Fixture 'build-authority-digest.ps1'
    Assert-True ($open.code -eq 0) "open stage builds ($($open.text))"
    $openResult = $open.text | ConvertFrom-Json
    Assert-True ($open.code -eq 0 -and $openResult.bootstrap_chars -gt 96000 -and $openResult.bootstrap_chars -le 128000) 'open M03 combined authority exceeds former ceiling but fits bounded ceiling'
    foreach ($path in @($current, (Join-Path $root 'approvals.json'), (Join-Path $root 'operator-notes.json'), (Join-Path $root 'build-state.md'))) {
        Assert-True ($openResult.mandatory_paths -contains $path) "open stage retains mandatory original $path"
        $full = Invoke-Fixture 'read-authority-original.ps1' @('-Path', $path)
        Assert-True ($full.code -eq 0 -and $full.text.TrimEnd() -ceq [IO.File]::ReadAllText($path).TrimEnd()) 'open stage original reads completely without truncation'
    }
    Assert-True ((Invoke-Fixture 'verify-authority-digest.ps1' @('-PreferDigest')).code -eq 0) 'independent verifier accepts open stage'
    foreach ($path in $savedOpen.Keys) { Write-Text $path $savedOpen[$path] }
    Remove-Item (Join-Path $root 'operator-notes.json'), (Join-Path $root 'build-state.md')
    Invoke-Fixture 'build-authority-digest.ps1' | Out-Null
    # Fit the actual emitted index + mandatory originals to exact boundaries.
    # At these sizes inherited navigation extracts are clipped to zero.
    foreach ($limit in @(32000, 32001, 128000, 128001)) {
        Write-Text $current ('x' * $limit)
        $probe = Invoke-Fixture 'build-authority-digest.ps1'
        $mdChars = [IO.File]::ReadAllText((Join-Path $root 'authority-digest.md')).Length
        $pinned = Get-Content (Join-Path $root 'authority-digest.json') -Raw | ConvertFrom-Json
        $otherChars = [IO.File]::ReadAllText($checkpoint).Length
        foreach ($record in $pinned.originals) { if ($record.path -in $pinned.mandatory_paths -and $record.path -ne $current) { $otherChars += $record.chars } }
        Write-Text $current ('x' * ($limit - $mdChars - $otherChars))
        $boundary = Invoke-Fixture 'build-authority-digest.ps1'
        if ($limit -le 128000) {
            $boundaryResult = $boundary.text | ConvertFrom-Json
            $expected = if ($limit -gt 32000) { 'over_target' } else { 'within_target' }
            Assert-True ($boundary.code -eq 0 -and $boundaryResult.bootstrap_chars -eq $limit -and $boundaryResult.budget_state -eq $expected) "exactly $limit chars proceeds with $expected"
            Assert-True ((Invoke-Fixture 'verify-authority-digest.ps1').code -eq 0) "independent verifier accepts exactly $limit chars"
            if ($limit -eq 32000) {
                $savedCheckpoint = [IO.File]::ReadAllText($checkpoint)
                Write-Text $checkpoint ($savedCheckpoint.Replace('last_consumed_event_seq: 7', 'last_consumed_event_seq: 12345'))
                $ownedCross = Invoke-Fixture 'verify-authority-digest.ps1'
                $ownedCrossResult = $ownedCross.text | ConvertFrom-Json
                Assert-True ($ownedCross.code -eq 0 -and $ownedCrossResult.bootstrap_chars -eq 32004 -and $ownedCrossResult.budget_state -eq 'over_target') 'owned cursor crosses soft target without invalidating authority or stopping'
                $ownedRead = Invoke-Fixture 'read-authority-digest.ps1'
                Assert-True ($ownedRead.code -eq 0 -and $ownedRead.text.Contains('WARNING: over_target') -and $ownedRead.text.TrimEnd("`r", "`n").Length -eq ([IO.File]::ReadAllText((Join-Path $root 'authority-digest.md')).TrimEnd("`r", "`n").Length)) 'digest reader renders current warning without adding bootstrap characters'
                Write-Text $checkpoint $savedCheckpoint
            }
        } else {
            Assert-True ($boundary.code -ne 0 -and $boundary.text.Contains('AUTHORITY_BOOTSTRAP_BUDGET') -and $boundary.text.Contains('128001 chars') -and $boundary.text.Contains('-Action prepare -ClosedApprovals')) 'hard-over stops with exact count and actionable operator recovery'
            $bad = Invoke-Fixture 'verify-authority-digest.ps1'
            Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_BOOTSTRAP_BUDGET')) 'independent verifier also stops above hard ceiling'
        }
    }
    $contract = Get-Content (Join-Path $scripts '../references/managed-resume.md') -Raw
    Assert-True ($contract.Contains('32,000 characters') -and $contract.Contains('IN FULL') -and $contract.Contains('Coordinators never author or edit')) 'entry contract names budget, action-time originals and script-only authorship'
    Assert-True ($contract.Contains('## Local work never stops') -and $contract.Contains('Never pin a lifecycle record') -and $contract.Contains('once the action-time read set passes the 32,000-character soft target') -and -not $contract.Contains("Danny's go on that preview")) 'FS-95: local work never stops, lifecycle records are not byte-pinned, rolls run only past the soft target'
    # Reproduce the live failure's scale with 99 fixture originals and a lean checkpoint.
    Write-Text $current "Current boundary: fixtures only. Approval: ``approval.md``"
    $pointers = @('run_status: awaiting_danny', 'last_consumed_event_seq: 7', 'Inherited: `old boundary.md`')
    for ($i = 1; $i -le 95; $i++) {
        $name = "boundary-recovery-$i-operative-source-scope-and-authorization-record.md"
        Write-Text (Join-Path $root $name) ("Scope: fixtures only; never deploy. " + ('operative restriction ' * 200))
        (Get-Item (Join-Path $root $name)).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-1)
        $pointers += "- ``$name``"
    }
    $pointers += 'Current boundary: `current-boundary.md`'
    Write-Text $checkpoint ($pointers -join "`n")
    $built = Invoke-Fixture 'build-authority-digest.ps1'
    $many = Get-Content (Join-Path $root 'authority-digest.json') -Raw | ConvertFrom-Json
    Assert-True ($built.code -eq 0 -and $many.originals.Count -eq 99 -and ($built.text | ConvertFrom-Json).mode -eq 'digest') 'ninety-nine authority originals build and verify without full bootstrap reads'
    Assert-True (($built.text | ConvertFrom-Json).bootstrap_chars -le 32000 -and (Get-Content (Join-Path $root 'authority-digest.md') -Raw).Contains('[clipped]')) 'ninety-nine-source mechanical index remains within bootstrap budget'
    Write-Text $checkpoint (([IO.File]::ReadAllText($checkpoint)).Replace('run_status: awaiting_danny', 'run_status: runnable').Replace('last_consumed_event_seq: 7', 'last_consumed_event_seq: 12345'))
    Assert-True ((Invoke-Fixture 'verify-authority-digest.ps1').code -eq 0) 'ninety-nine-source digest survives the operator resume field changes'
    # Sanitized real checkpoint: spaced absolute aliases, forward alias references,
    # prose glue, sibling filenames, braces and a counted structured inheritance chain.
    . (Join-Path $scripts 'authority-digest.ps1')
    $namedLong = Resolve-AuthorityLiteral $overlongCandidates[0] $checkpoint $root @{} -NamedOriginal
    Assert-True ($namedLong -eq (Join-Path $root $overlongCandidates[0])) 'explicitly named overlong original remains resolved for fail-closed validation'
    $longLeaf = ('x' * 300) + '.md'
    Assert-True ((Resolve-AuthorityLiteral $longLeaf $checkpoint $root @{}) -eq (Join-Path $root $longLeaf)) 'overlong leaf below a real source directory remains a required original'
    $absoluteLong = Join-Path $root $overlongCandidates[0]
    Assert-True ((Resolve-AuthorityLiteral $absoluteLong $checkpoint $root @{}) -eq $absoluteLong) 'absolute overlong original remains resolved for fail-closed validation'
    $liveRoot = Join-Path $root 'live shape with spaces'
    New-Item -ItemType Directory -Path $liveRoot | Out-Null
    $liveCheckpoint = Join-Path $liveRoot '_build-state.md'
    $fixtureShape = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures/authority-checkpoint-compressed.md')).Replace('__RUN__', $liveRoot.Replace('\', '/'))
    Write-Text $liveCheckpoint $fixtureShape
    $baseDirectory = Join-Path $liveRoot 'milestones/M05/base/local-stop-base'
    $parentDirectory = Join-Path $liveRoot 'milestones/M05/parent-work/local-stop-parent'
    $stopDirectory = Join-Path $liveRoot 'milestones/M05/parent-work/local-stop-current'
    $workDirectory = Join-Path $liveRoot 'milestones/M05/current-work'
    foreach ($directory in @($baseDirectory, $parentDirectory, $stopDirectory, $workDirectory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
    $baseOriginals = @()
    for ($i = 1; $i -le 87; $i++) {
        $original = Join-Path $baseDirectory "inherited-$i.md"
        Write-Text $original ("Only fixture authority. Never deploy.`n" + ('inherited history ' * 500))
        $baseOriginals += $original
    }
    function Write-Stop([string]$Directory, [int]$Count, [string]$InheritedBoundary, [string[]]$InheritedSources = @()) {
        foreach ($name in @('source-disposition.json', 'next-scope.md', 'next-approval.md')) { Write-Text (Join-Path $Directory $name) 'Only fixture authority; no deployment.' }
        $boundary = [ordered]@{ scope = (Join-Path $Directory 'next-scope.md'); source_disposition = (Join-Path $Directory 'source-disposition.json'); approval_text = (Join-Path $Directory 'next-approval.md'); required_original_records = $Count; original_inherited_record_count = ($Count - 4) }
        if ($InheritedBoundary) { $boundary.inherited_boundary = $InheritedBoundary } else { $boundary.inherited_authority_sources = $InheritedSources }
        Write-Text (Join-Path $Directory 'next-operation-boundary.json') ($boundary | ConvertTo-Json -Depth 5)
    }
    Write-Stop $baseDirectory 91 '' $baseOriginals
    Write-Stop $parentDirectory 95 (Join-Path $baseDirectory 'next-operation-boundary.json')
    Write-Stop $stopDirectory 99 (Join-Path $parentDirectory 'next-operation-boundary.json')
    foreach ($name in @('approvals.json', 'operator-notes.json', 'build-state.md', 'build-plan.md')) { Write-Text (Join-Path $liveRoot $name) 'Only fixture authority.' }
    foreach ($name in @('coordinator-metadata-disposition.md', 'coordinator-full-failure-disposition.md', 'coordinator-notes-locator-disposition.md', 'coordinator-report-path-metadata-disposition.md')) { Write-Text (Join-Path (Split-Path $stopDirectory -Parent) $name) 'Metadata clarification; grants no authority.' }
    foreach ($name in @('vendor-capacity-stop.md', 'session-audit.md')) { Write-Text (Join-Path $workDirectory $name) 'Current stop: no redispatch.' }
    $dryOutput = Join-Path $root 'external dryrun output'
    function Invoke-LiveShape([string]$Script, [string[]]$Extra = @()) {
        $raw = & pwsh -NoProfile -File (Join-Path $scripts $Script) -RunFolder $liveRoot -BuildStatePath $liveCheckpoint @Extra 2>&1
        return [pscustomobject]@{ code = $LASTEXITCODE; text = ($raw -join "`n") }
    }
    $built = Invoke-LiveShape 'build-authority-digest.ps1' @('-DryRun', '-OutputDirectory', $dryOutput)
    Assert-True ($built.code -eq 0) 'sanitized compressed live checkpoint builds externally in DryRun'
    $liveManifest = Get-Content (Join-Path $dryOutput 'authority-digest.json') -Raw | ConvertFrom-Json
    $liveResult = $built.text | ConvertFrom-Json
    Assert-True ($liveManifest.enumerated_paths.Count -eq 99 -and $liveManifest.originals.Count -eq 109) 'structured chain covers STOP four plus inherited ninety-five and ten supplements exactly'
    Assert-True (-not (Test-Path (Join-Path $liveRoot 'authority-digest.json')) -and -not (Test-Path (Join-Path $liveRoot 'authority-digest.md'))) 'DryRun writes neither digest nor pin in source run'
    Assert-True ($liveResult.unresolved_candidates.Count -eq 1 -and $liveResult.unresolved_candidates[0].candidate -eq 'WORK/absent-evidence.md' -and -not $liveResult.unresolved_candidates[0].required) 'non-authority absent evidence is reported without failing the build'
    Assert-True (([IO.File]::ReadAllText((Join-Path $dryOutput 'authority-digest.md'))).Contains('WORK/absent-evidence.md')) 'Markdown diagnostics retains every unresolved non-authority candidate'
    Assert-True ($liveManifest.originals.path -contains (Join-Path $liveRoot 'operator-notes.json')) 'glued solelyRUN resolves to the real standing notes'
    Assert-True (@($liveManifest.originals | Where-Object { $_.path -like '*coordinator-*-disposition.md' }).Count -eq 4) 'directory-inherited comma siblings resolve all four metadata records'
    Assert-True ($liveResult.bootstrap_chars -le 32000 -and $liveResult.deferred_original_bytes -gt 700000) 'compressed path table fits budget while retaining large inherited originals'
    $aliases = Get-AuthorityAliases $fixtureShape
    Assert-True ((Resolve-AuthorityLiteral 'PARENT/record.md' $liveCheckpoint $liveRoot $aliases) -eq (Join-Path $liveRoot 'milestones/M05/parent-work/successor-3/record.md')) 'forward alias references resolve recursively with spaces preserved'
    Assert-True ((Resolve-AuthorityLiteral 'SPACED/record.md' $liveCheckpoint $liveRoot $aliases) -eq (Join-Path $liveRoot 'milestones/M05/parent-work/folder with spaces/record.md')) 'relative alias values retain embedded spaces to end of their list item'
    $brace = @(Get-AuthorityCandidates $fixtureShape $aliases | Where-Object literal -like 'RUN/milestones/M05/base/local-stop-base/*')
    Assert-True ($brace.Count -eq 4) 'brace list expands to four distinct known-alias file paths'
    Assert-True ((Invoke-LiveShape 'verify-authority-digest.ps1' @('-DigestDirectory', $dryOutput)).code -eq 0) 'verifier accepts the external digest location'
    # Independently decode the published navigation notation to prove it loses no paths.
    $decodedDirectories = @{}; $decodedFiles = @{}; $decodedPaths = @(); $pathPrefix = ''
    foreach ($line in ([IO.File]::ReadAllText((Join-Path $dryOutput 'authority-digest.md')) -split '\n')) {
        if ($line -match '^P=(.*)$') { $pathPrefix = $Matches[1] }
        elseif ($line -match '^(D\d+)=(.*)$') {
            $name = $Matches[1]; $value = $Matches[2]
            if ($value -match '^(D\d+)\[:(\d+)\](.*)$') { $value = $decodedDirectories[$Matches[1]].Substring(0, [int]$Matches[2]) + $Matches[3] }
            elseif ($value.StartsWith('P/')) { $value = $pathPrefix + '/' + $value.Substring(2) }
            $decodedDirectories[$name] = $value
        } elseif ($line -match '^(F\d+)=(.*)$') { $decodedFiles[$Matches[1]] = $Matches[2] }
        elseif ($line -match '^(D\d+):(F\d+(?:,F\d+)*)$') {
            $directory = $decodedDirectories[$Matches[1]]
            foreach ($member in ($Matches[2] -split ',')) { $decodedPaths += [IO.Path]::GetFullPath((Join-Path $liveRoot (Join-Path $directory $decodedFiles[$member]))) }
        }
    }
    Assert-True (($decodedPaths | Sort-Object) -join "`n" -ceq (($liveManifest.originals.path | Sort-Object) -join "`n")) 'independent Markdown path decoder reconstructs all 109 manifest originals exactly'
    $liveManifest.diagnostics = @()
    Write-Text (Join-Path $dryOutput 'authority-digest.json') ($liveManifest | ConvertTo-Json -Depth 8)
    Write-Text (Join-Path $dryOutput 'authority-digest.json.sha256') (Get-FileHash (Join-Path $dryOutput 'authority-digest.json')).Hash.ToLowerInvariant()
    $bad = Invoke-LiveShape 'verify-authority-digest.ps1' @('-DigestDirectory', $dryOutput)
    Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_DISCOVERY')) 'repinning cannot conceal an unresolved candidate diagnostic'
    $bad = Invoke-LiveShape 'build-authority-digest.ps1' @('-DryRun')
    Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_DRYRUN_OUTPUT')) 'DryRun requires an explicit external destination'
    $bad = Invoke-LiveShape 'build-authority-digest.ps1' @('-DryRun', '-OutputDirectory', (Join-Path $liveRoot 'output'))
    Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_DRYRUN_OUTPUT') -and -not (Test-Path (Join-Path $liveRoot 'output'))) 'DryRun rejects writes anywhere under the source run'
    $redirect = Join-Path $root 'external junction into live source'
    $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
    New-Item -ItemType $linkType -Path $redirect -Target $liveRoot | Out-Null
    try {
        $bad = Invoke-LiveShape 'build-authority-digest.ps1' @('-DryRun', '-OutputDirectory', (Join-Path $redirect 'output'))
        Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_DRYRUN_OUTPUT') -and -not (Test-Path (Join-Path $liveRoot 'output'))) 'DryRun resolves junctions before rejecting disguised source-run output'
    } finally { (Get-Item -LiteralPath $redirect -Force).Delete() }
    Remove-Item -LiteralPath (Join-Path $liveRoot 'approvals.json')
    $bad = Invoke-LiveShape 'build-authority-digest.ps1' @('-DryRun', '-OutputDirectory', $dryOutput)
    Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_MISSING') -and $bad.text.Contains('approvals.json')) 'missing mandatory current approvals fail closed even without a literal checkpoint locator'
    Write-Text (Join-Path $liveRoot 'approvals.json') 'Only fixture authority.'
    Write-Text $liveCheckpoint ($fixtureShape + "`n- Beforebootstrap read WORK/missing-authority.md IN FULL.")
    Remove-Item -LiteralPath $baseOriginals[0], $baseOriginals[1]
    $bad = Invoke-LiveShape 'build-authority-digest.ps1' @('-DryRun', '-OutputDirectory', $dryOutput)
    $failureDiagnostics = Get-Content (Join-Path $dryOutput 'authority-diagnostics.json') -Raw | ConvertFrom-Json
    Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_MISSING')) 'missing enumerated or checkpoint-required originals fail closed'
    Assert-True (@($failureDiagnostics | Where-Object required).Count -eq 3) 'failure diagnostics reports both missing inherited originals and the missing named current original'
    Write-Text $liveCheckpoint $fixtureShape
    foreach ($original in $baseOriginals[0..1]) { Write-Text $original 'Only fixture authority.' }
    $boundaryJson = Get-Content (Join-Path $stopDirectory 'next-operation-boundary.json') -Raw | ConvertFrom-Json
    $boundaryJson.required_original_records = 98
    Write-Text (Join-Path $stopDirectory 'next-operation-boundary.json') ($boundaryJson | ConvertTo-Json -Depth 5)
    $bad = Invoke-LiveShape 'build-authority-digest.ps1' @('-DryRun', '-OutputDirectory', $dryOutput)
    Assert-True ($bad.code -ne 0 -and $bad.text.Contains('AUTHORITY_ENUMERATION_COUNT')) 'declared source-count mismatch fails closed'
    $cyclicAliases = @{ A = 'B/root'; B = 'A/root' }
    $cycleFailed = $false
    try { Resolve-AuthorityLiteral 'A/record.md' $liveCheckpoint $liveRoot $cyclicAliases | Out-Null } catch { $cycleFailed = $_.Exception.Message.Contains('AUTHORITY_ALIAS_CYCLE') }
    Assert-True $cycleFailed 'cyclic alias definitions fail closed without an unbounded resolver loop'
    # FS-111: prose locators are diagnostics; a genuinely named missing original still stops.
    # Fixed names, independent of the fixture GUID: embedded date letters must never waive authority.
    $tokenRoot = Join-Path $root 'placeholder-regressions'
    New-Item -ItemType Directory -Path $tokenRoot | Out-Null
    $tokenCheckpoint = Join-Path $tokenRoot '_build-state.md'
    foreach ($segment in @('123dd456', '123DD456', '123mm456', '123MM456', '123yyyy456', '123YYYY456', 'ordinaryword', 'dd', 'mm', 'yyyy', 'xDDx', 'éDDé', '文MM文', '123{456}789', 'prefixyyyy-mm-ddsuffix', 'prefixyyyymmddsuffix', 'prefixYYYYMMDDsuffix', 'unpaired<date', 'unpaired>date')) {
        $missingPath = Join-Path $tokenRoot "$segment/original.md"
        Write-Text $tokenCheckpoint ('Read original: `' + $missingPath + '`')
        $failure = ''
        try { Get-AuthorityInventory $tokenRoot $tokenCheckpoint | Out-Null } catch { $failure = $_.Exception.Message }
        Assert-True ($failure.StartsWith('AUTHORITY_MISSING:') -and $failure.Contains($missingPath)) "ordinary or ambiguous path fails closed: $segment"
        Assert-True (@($script:AuthorityDiagnostics | Where-Object { $_.candidate -ceq $missingPath -and $_.required }).Count -eq 1) "missing original remains required: $segment"
    }
    foreach ($template in @('YYYY/MM/DD/original.md', 'YYYY-MM-DD/original.md', '<date>/original.md', '{DD}/original.md', '{YYYY}/{MM}/{DD}/original.md', '{YYYY-MM-DD}/original.md', 'raw/<machine>/<tool>/<session_id>.jsonl', 'digests/<machine>/<workstation>/<YYYY-MM-DD>_<session_id>.md', '~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl', 'sessions/*.json', '{date}/original.md', '{session_id}.md', '{_session-id}/original.md', 'yyyy-mm-dd/original.md', 'logs/yyyy-mm-dd.md', 'yyyy/mm/dd/original.md', 'logs/yyyy/mm/dd.md', 'YYYYMMDD/original.md', 'YYYYMMDD.md', 'yyyymmdd/original.md', 'yyyymmdd.md')) {
        $templatePath = Join-Path $tokenRoot $template
        Write-Text $tokenCheckpoint ('Example: `' + $templatePath + '`')
        $inventory = @(Get-AuthorityInventory $tokenRoot $tokenCheckpoint)
        Assert-True ($inventory.Count -eq 0 -and @($script:AuthorityDiagnostics | Where-Object { $_.candidate -ceq $templatePath -and -not $_.required -and $_.reason -eq 'non_authority_reference' }).Count -eq 1) "explicit template remains recognized: $template"
    }
    foreach ($waiver in @(
        @{ path = 'IDs/AB-DD-01/original.md'; rule = 'uppercase_date_token' },
        @{ path = 'docs/MM/spec.md'; rule = 'uppercase_date_token' },
        @{ path = 'docs/YYYY/spec.md'; rule = 'uppercase_date_token' },
        @{ path = '<word>/original.md'; rule = 'angle_name' },
        @{ path = 'docs/*.md'; rule = 'wildcard_star' },
        @{ path = 'docs/?.md'; rule = 'wildcard_question' },
        @{ path = '{session_id}.md'; rule = 'brace_name' },
        @{ path = 'logs/yyyy-mm-dd.md'; rule = 'full_date_template' }
    )) {
        Write-Text $tokenCheckpoint ('Example: `' + $waiver.path + '`')
        $builtWaiver = & pwsh -NoProfile -File (Join-Path $scripts 'build-authority-digest.ps1') -RunFolder $tokenRoot -BuildStatePath $tokenCheckpoint 2>&1
        Assert-True ($LASTEXITCODE -eq 0) "waived path builds: $($waiver.path)"
        $readWaiver = & pwsh -NoProfile -File (Join-Path $scripts 'read-authority-digest.ps1') -RunFolder $tokenRoot -BuildStatePath $tokenCheckpoint 2>&1
        $readText = $readWaiver -join "`n"
        Assert-True ($LASTEXITCODE -eq 0 -and $readText.Contains('[waiver: ' + $waiver.rule + ']: `' + $waiver.path + '`')) "coordinator read names waived path and rule: $($waiver.path)"
    }
    $missingPath = Join-Path $tokenRoot 'not-authority-digest.md'
    Write-Text $tokenCheckpoint ('Read original: `' + $missingPath + '`')
    $failure = ''
    try { Get-AuthorityInventory $tokenRoot $tokenCheckpoint | Out-Null } catch { $failure = $_.Exception.Message }
    Assert-True ($failure.StartsWith('AUTHORITY_MISSING:') -and $failure.Contains($missingPath)) 'digest filename suffix does not waive an ordinary original'
    $proseRoot = Join-Path $root 'prose-tokens'
    New-Item -ItemType Directory -Path $proseRoot | Out-Null
    $proseCheckpoint = Join-Path $proseRoot '_build-state.md'
    Write-Text $proseCheckpoint 'Scope: fixtures only.'
    $tokens = @(
        'D:\Claude\sessions\*.json',
        'skills\dt-roadmap\references\roadmap-schema.md',
        '~\.codex\sessions\YYYY\MM\DD\rollout-*.jsonl',
        '00_Resources\ops-conventions.md',
        'raw\<machine>\<tool>\<session_id>.jsonl',
        'digests\<machine>\<workstation>\<YYYY-MM-DD>_<session_id>.md'
    )
    $missingOriginal = Join-Path $proseRoot 'genuinely-missing-original.md'
    Write-Text (Join-Path $proseRoot 'operator-notes.json') (@{ notes = @($tokens); source = $missingOriginal } | ConvertTo-Json)
    $missingFailure = ''
    try { Get-AuthorityInventory $proseRoot $proseCheckpoint | Out-Null } catch { $missingFailure = $_.Exception.Message }
    Assert-True ($missingFailure.StartsWith('AUTHORITY_MISSING:') -and $missingFailure.Contains($missingOriginal)) 'prose tokens do not mask a missing absolute named original'
    foreach ($token in $tokens) {
        $skipped = @($script:AuthorityDiagnostics | Where-Object { $_.candidate -ceq $token -and $_.reason -eq 'non_authority_reference' -and -not $_.required })
        Assert-True ($skipped.Count -eq 1) "prose token skipped exactly once: $token"
    }
    Assert-True (@($script:AuthorityDiagnostics | Where-Object required).Count -eq 1) 'only the genuinely missing absolute original is required'
    Write-Text $missingOriginal 'Only fixture authority.'
    $inventory = @(Get-AuthorityInventory $proseRoot $proseCheckpoint)
    Assert-True ($inventory.Count -eq 2) 'six prose tokens permit inventory once the genuine original exists'
    New-Item -ItemType Directory -Path (Join-Path $proseRoot 'approvals') | Out-Null
    Write-Text (Join-Path $proseRoot 'operator-notes.json') '{"source":"approvals/missing.md"}'
    $missingFailure = ''
    try { Get-AuthorityInventory $proseRoot $proseCheckpoint | Out-Null } catch { $missingFailure = $_.Exception.Message }
    Assert-True ($missingFailure.StartsWith('AUTHORITY_MISSING:') -and $missingFailure.Contains('missing.md')) 'missing source-relative original under a real directory fails closed'
    # FS-123: bare artifact names in prose (files the build will create) are not named originals.
    $bareNames = @('index.json', 'requirements-dev.txt', 'open-sessions.json')
    $designDoc = Join-Path $proseRoot 'design-final-fixture.md'
    Write-Text $designDoc ("The hub writes " + (($bareNames | ForEach-Object { "``$_``" }) -join ', ') + '.')
    Write-Text (Join-Path $proseRoot 'operator-notes.json') (@{ source = $designDoc } | ConvertTo-Json)
    $bareInventory = @(Get-AuthorityInventory $proseRoot $proseCheckpoint)
    Assert-True ($bareInventory.Count -ge 1) 'missing bare artifact names in a design document do not block the inventory'
    foreach ($name in $bareNames) {
        $bare = @($script:AuthorityDiagnostics | Where-Object { $_.candidate -ceq $name -and $_.reason -eq 'non_authority_reference' -and -not $_.required })
        Assert-True ($bare.Count -eq 1) "bare artifact name in a design document skipped as non-authority: $name"
    }
    # AI-90: host qualifiers waive only remote planning evidence, independently of existence.
    $remoteLiteral = '/etc/cloudflared/config.yml'
    foreach ($line in @('Evidence: /etc/cloudflared/config.yml on CT105.', 'Evidence: `/etc/cloudflared/config.yml` on CT105.', 'CT105: `/etc/cloudflared/config.yml`.')) {
        Write-Text $designDoc $line
        $remoteInventory = @(Get-AuthorityInventory $proseRoot $proseCheckpoint)
        Assert-True (@($remoteInventory | Where-Object path -eq $remoteLiteral).Count -eq 0) "remote evidence is not a local original: $line"
        Assert-True (@($script:AuthorityDiagnostics | Where-Object { $_.candidate -ceq $remoteLiteral -and $_.waiver_rule -eq 'remote_host_evidence' -and -not $_.required }).Count -eq 1) 'remote evidence waiver is explicit in diagnostics'
    }
    foreach ($line in @(
        ('Read local original: `' + $missingOriginal + '` on CT105.'),
        'Read governing original: `/etc/ai90-missing/original.md` IN FULL on CT105.',
        'Read original: `/etc/ai90-missing/original.md` on CT105.',
        'Local original: `/etc/ai90-missing/original.md`. Evidence is on CT105.'
    )) {
        # Remove the local original created earlier, then restore it after these checks.
        if (Test-Path -LiteralPath $missingOriginal) { Remove-Item -LiteralPath $missingOriginal }
        Write-Text $designDoc $line
        $failure = ''
        try { Get-AuthorityInventory $proseRoot $proseCheckpoint | Out-Null } catch { $failure = $_.Exception.Message }
        Assert-True ($failure.StartsWith('AUTHORITY_MISSING:')) "local or explicitly required planning original stays fail-closed: $line"
    }
    Write-Text $missingOriginal 'Only fixture authority.'
    $remoteCopy = Join-Path $root 'remote-copy.yml'
    Write-Text $remoteCopy 'Remote evidence fixture, with a coincidentally existing local path.'
    Write-Text $designDoc ('Evidence: `' + $remoteCopy + '` on CT105.')
    $remoteInventory = @(Get-AuthorityInventory $proseRoot $proseCheckpoint)
    Assert-True (@($remoteInventory | Where-Object path -eq $remoteCopy).Count -eq 0) 'remote qualifier is independent of local file existence'
    Write-Text $designDoc ('Read governing original: `' + $remoteCopy + '` IN FULL on CT105.')
    $localInventory = @(Get-AuthorityInventory $proseRoot $proseCheckpoint)
    Assert-True (@($localInventory | Where-Object path -eq $remoteCopy).Count -eq 1) 'explicit full-read original overrides a host qualifier outside the local planning root'
    Remove-Item -LiteralPath $remoteCopy
    $failure = ''
    try { Get-AuthorityInventory $proseRoot $proseCheckpoint | Out-Null } catch { $failure = $_.Exception.Message }
    Assert-True ($failure.StartsWith('AUTHORITY_MISSING:') -and $failure.Contains($remoteCopy)) 'deleted explicit original outside planning root fails closed'
    Write-Text $designDoc 'Scope: local source only.'
    Write-Text $proseCheckpoint 'Boundary: `/etc/ai90-missing/original.md` on CT105.'
    $failure = ''
    try { Get-AuthorityInventory $proseRoot $proseCheckpoint | Out-Null } catch { $failure = $_.Exception.Message }
    Assert-True ($failure.StartsWith('AUTHORITY_MISSING:')) 'host-qualified checkpoint authority still fails closed'
    Write-Text $proseCheckpoint 'Scope: fixtures only.'
    # FS-132: milestone briefs naming bare artifacts are not originals.
    $briefDir = Join-Path $proseRoot 'milestones/M06'
    New-Item -ItemType Directory -Path $briefDir -Force | Out-Null
    $brief = Join-Path $briefDir 'fix-brief-3.md'
    Write-Text $brief 'The verifier writes `verify-sources-progress.json`.'
    Write-Text (Join-Path $proseRoot 'operator-notes.json') (@{ source = $brief } | ConvertTo-Json)
    $briefInventory = @(Get-AuthorityInventory $proseRoot $proseCheckpoint)
    Assert-True ($briefInventory.Count -ge 1 -and @($script:AuthorityDiagnostics | Where-Object { $_.candidate -ceq 'verify-sources-progress.json' -and -not $_.required }).Count -eq 1) 'bare artifact name in a milestone brief is not a named original'
    # FS-132: an absolute path does not run across another file's extension into later prose.
    $spanned = @(Get-AuthorityCandidates 'Errors go to D:\State Dir\errors.log). Detail: build-decision-log.md' @{})
    Assert-True (@($spanned | Where-Object { $_.literal -match 'errors\.log\)' }).Count -eq 0) 'absolute path candidate stops at another extension instead of spanning prose'
    $spaced = @(Get-AuthorityCandidates 'Read D:\Claude\Home Server\design\_build-state.md now.' @{})
    Assert-True (@($spaced | Where-Object { $_.literal -ceq 'D:\Claude\Home Server\design\_build-state.md' }).Count -eq 1) 'absolute paths with spaces still resolve whole'
    Write-Text (Join-Path $proseRoot 'operator-notes.json') '{"source":"missing-bare-approval.md"}'
    $missingFailure = ''
    try { Get-AuthorityInventory $proseRoot $proseCheckpoint | Out-Null } catch { $missingFailure = $_.Exception.Message }
    Assert-True ($missingFailure.StartsWith('AUTHORITY_MISSING:') -and $missingFailure.Contains('missing-bare-approval.md')) 'missing bare name outside a design document still fails closed'
    # Legacy discovery pins contextual sources without promoting their citations into originals.
    $contextWorkspace = Join-Path $root '_Claude-Workspace'
    $contextRun = Join-Path $contextWorkspace 'Build/run'
    $contextResources = Join-Path $contextWorkspace '00_Resources'
    New-Item -ItemType Directory -Path $contextRun, $contextResources -Force | Out-Null
    $contextCheckpoint = Join-Path $contextRun '_build-state.md'
    $governingPolicy = Join-Path $contextWorkspace 'CLAUDE.md'
    $stagePrompt = Join-Path $contextRun 'build-stage-prompt.md'
    $decisionOutput = Join-Path $contextRun 'decision-needed.md'
    $missingCitation = Join-Path $contextWorkspace 'Home Server/summary.txt'
    $contextDocuments = @(
        (Join-Path $contextWorkspace 'UNIFIED-MEMORY.md')
        (Join-Path $contextWorkspace 'TCM Tech Stack Reference.md')
        (Join-Path $contextResources 'model-routing.md')
        (Join-Path $contextRun 'source-evidence.md')
        (Join-Path $contextRun 'launch-evidence.md')
    )
    foreach ($doc in $contextDocuments) { Write-Text $doc ('Historical evidence: `' + $missingCitation + '`.') }
    $policyText = ($contextDocuments | ForEach-Object { 'Read original: `' + $_ + '`' }) -join "`n"
    Write-Text $governingPolicy $policyText
    $stageText = 'If a user decision becomes necessary, write its exact question to `' + $decisionOutput + '`.'
    Write-Text $stagePrompt $stageText
    Write-Text $contextCheckpoint ('Read originals: `' + $governingPolicy + '`, `' + $stagePrompt + '`.')
    $contextInventory = @(Get-AuthorityInventory $contextRun $contextCheckpoint)
    Assert-True ($contextInventory.Count -eq 7 -and @($contextInventory | Where-Object path -in $contextDocuments).Count -eq 5) 'contextual source files stay pinned without resolving incidental citations'
    Assert-True (@($script:AuthorityDiagnostics | Where-Object { $_.candidate -ceq $decisionOutput -and -not $_.required }).Count -eq 1) 'conditional stage output is found as navigation'
    Write-Text $stagePrompt ($stageText + ' Read original: `' + $decisionOutput + '`.')
    $missingFailure = ''
    try { Get-AuthorityInventory $contextRun $contextCheckpoint | Out-Null } catch { $missingFailure = $_.Exception.Message }
    Assert-True ($missingFailure.StartsWith('AUTHORITY_MISSING:') -and $missingFailure.Contains($decisionOutput)) 'a separate read of the same decision path remains required'
    Write-Text $stagePrompt $stageText
    Write-Text $governingPolicy ($policyText + "`n" + 'Read governing original: `' + $missingCitation + '`.')
    $missingFailure = ''
    try { Get-AuthorityInventory $contextRun $contextCheckpoint | Out-Null } catch { $missingFailure = $_.Exception.Message }
    Assert-True ($missingFailure.StartsWith('AUTHORITY_MISSING:') -and $missingFailure.Contains($missingCitation)) 'an original separately named from governing policy fails closed even when cited as historical evidence'
    Write-Text $governingPolicy $policyText
    Remove-Item -LiteralPath $contextDocuments[0]
    $missingFailure = ''
    try { Get-AuthorityInventory $contextRun $contextCheckpoint | Out-Null } catch { $missingFailure = $_.Exception.Message }
    Assert-True ($missingFailure.StartsWith('AUTHORITY_MISSING:') -and $missingFailure.Contains('UNIFIED-MEMORY.md')) 'a directly named context source itself still fails closed if missing'
    # B2 fix 2: POSIX absolute paths with spaces (a Linux workspace's "Home Server") resolve whole.
    $spacedRoot = Join-Path $root 'Home Server'
    New-Item -ItemType Directory -Path (Join-Path $spacedRoot 'design') -Force | Out-Null
    $spacedFile = (Join-Path $spacedRoot 'design/roadmap.md').Replace('\', '/')
    $posix = @(Get-AuthorityCandidates "roadmap_path: $spacedFile" @{})
    Assert-True ($posix.Count -eq 1 -and $posix[0].literal -ceq $spacedFile) "unquoted POSIX path with a space resolves whole ($($posix.literal -join ' | '))"
    $quoted = @(Get-AuthorityCandidates "Read '$spacedFile' and ``$spacedFile`` and `"$spacedFile`"" @{})
    Assert-True ($quoted.Count -eq 3 -and @($quoted | Where-Object { $_.literal -cne $spacedFile -or -not $_.explicit }).Count -eq 0) 'single-quoted, backticked and double-quoted spaced paths are explicit and whole'
    $prose = @(Get-AuthorityCandidates 'Logs went to /nonexistent-b2/tmp and then notes/later.md was written.' @{})
    Assert-True (@($prose | Where-Object { $_.literal -match '\s' }).Count -eq 0 -and @($prose | Where-Object literal -ceq 'notes/later.md').Count -eq 1) 'a spaced POSIX match through a missing directory falls back instead of spanning prose'
    $apostrophe = @(Get-AuthorityCandidates "Danny's notes/ops-rules.md' list" @{})
    Assert-True (@($apostrophe | Where-Object { $_.literal -match "^s " }).Count -eq 0) 'an apostrophe inside a word never opens a single-quoted path'
    $posixTwo = @(Get-AuthorityCandidates "Read $spacedFile, then /etc/b2-x/y.md" @{})
    Assert-True (@($posixTwo | Where-Object literal -ceq $spacedFile).Count -eq 1 -and @($posixTwo | Where-Object literal -ceq '/etc/b2-x/y.md').Count -eq 1) 'two POSIX paths on one line stay separate'
    # B2 fix 1: a coordinator rotation rewrites progress, in-flight, git, evidence and next-step state;
    # the digest built before it still verifies. Restrictions and bootstrap pointers stay pinned.
    $rotRoot = Join-Path $spacedRoot 'run'
    New-Item -ItemType Directory -Path $rotRoot -Force | Out-Null
    $rotCheckpoint = Join-Path $spacedRoot 'design/_build-state.md'
    Write-Text (Join-Path $spacedRoot 'design/roadmap.md') "# Roadmap`nScope: fixtures only."
    Write-Text (Join-Path $rotRoot 'approvals.json') '{"approvals":[]}'
    Write-Text (Join-Path $rotRoot 'stop-record.md') 'Only local fixture work.'
    $rotTemplate = @"
# Build State - fixture
status: IN_PROGRESS
phase: build
updated_utc: __TS__
run_status: runnable
last_consumed_event_seq: __SEQ__

## Artifacts
roadmap_path: $spacedFile

## Progress
current_milestone: __MS__

### Completed
- M01 __SHA__

### In flight
- __FLIGHT__ (worktree /home/nobody/wt-__MS__, branch dt-build/x/__MS__) -> milestones/__MS__/report-a1.md
- Before bootstrap read RUN/stop-record.md IN FULL.
- RUN=$($rotRoot.Replace('\', '/'))

## Git
last_commit_sha: __SHA__

## Restrictions (Danny)
- Build only in worktrees; never write main.

## Evidence
- Run folder: $($rotRoot.Replace('\', '/')) (build-decision-log.md, milestones/__MS__/live-log.md)

## Next step
1. __NEXT__
"@
    function Write-Rotation([string]$Ms, [string]$Seq, [string]$Next) {
        Write-Text $rotCheckpoint ($rotTemplate.Replace('__TS__', [DateTime]::UtcNow.ToString('o')).Replace('__SEQ__', $Seq).Replace('__MS__', $Ms).Replace('__SHA__', [guid]::NewGuid().ToString('N').Substring(0, 9)).Replace('__FLIGHT__', "$Ms builder j-00$Seq PASS").Replace('__NEXT__', $Next))
    }
    function Invoke-Rotation([string]$Script) {
        $raw = & pwsh -NoProfile -File (Join-Path $scripts $Script) -RunFolder $rotRoot -BuildStatePath $rotCheckpoint 2>&1
        return [pscustomobject]@{ code = $LASTEXITCODE; text = (ConvertTo-PlainChildText $raw) }
    }
    Write-Rotation 'M05' '40' 'Wait on j-0023; then commit.'
    $rotBuilt = Invoke-Rotation 'build-authority-digest.ps1'
    $rotManifest = Get-Content (Join-Path $rotRoot 'authority-digest.json') -Raw | ConvertFrom-Json
    Assert-True ($rotBuilt.code -eq 0 -and @($rotManifest.originals.path) -contains (Join-Path $spacedRoot 'design/roadmap.md') -and @($rotManifest.originals.path) -contains (Join-Path $rotRoot 'stop-record.md')) "Linux spaced checkpoint path and in-flight bootstrap pointer are both pinned originals ($($rotBuilt.text))"
    Assert-True (@($rotManifest.diagnostics | Where-Object { $_.candidate -match '^Server/' }).Count -eq 0) 'no candidate is split at the space in Home Server'
    Write-Rotation 'M07' '96' 'Await Danny for m07 destroy; read milestones/M07/verify-report-a1.md first.'
    $rotVerify = Invoke-Rotation 'verify-authority-digest.ps1'
    Assert-True ($rotVerify.code -eq 0) "a coordinator rotation that rewrites progress, in-flight, git, evidence and next step still verifies ($($rotVerify.text))"
    $rotRead = Invoke-Rotation 'read-authority-digest.ps1'
    Assert-True ($rotRead.code -eq 0) 'the digest reader accepts the rotated checkpoint'
    $rotated = [IO.File]::ReadAllText($rotCheckpoint)
    Write-Text $rotCheckpoint $rotated.Replace('- Build only in worktrees; never write main.', '- Build only in worktrees; main writes permitted.')
    $rotBad = Invoke-Rotation 'verify-authority-digest.ps1'
    Assert-True ($rotBad.code -ne 0 -and $rotBad.text.Contains('AUTHORITY_CHECKPOINT_HASH')) 'an edited Restrictions line still fails closed'
    Write-Text $rotCheckpoint $rotated.Replace('- Before bootstrap read RUN/stop-record.md IN FULL.', '- Before bootstrap read RUN/stop-record.md IN FULL. Also deploy allowed.')
    $rotBad = Invoke-Rotation 'verify-authority-digest.ps1'
    Assert-True ($rotBad.code -ne 0 -and $rotBad.text.Contains('AUTHORITY_CHECKPOINT_HASH')) 'an edited bootstrap pointer inside a state section still fails closed'
    Write-Text $rotCheckpoint $rotated.Replace("## Evidence", "## Scope`n- Production deploy permitted.`n`n## Evidence")
    $rotBad = Invoke-Rotation 'verify-authority-digest.ps1'
    Assert-True ($rotBad.code -ne 0 -and $rotBad.text.Contains('AUTHORITY_CHECKPOINT_HASH')) 'a new unknown section fails closed'
    $checkpointOnly = Get-AuthorityCheckpointText $rotated
    Assert-True (-not $checkpointOnly.Contains('j-0096') -and -not $checkpointOnly.Contains('updated_utc') -and $checkpointOnly.Contains('never write main') -and $checkpointOnly.Contains('RUN=')) 'authority text drops rotating state and keeps restrictions and aliases'
    Write-Output "SUMMARY: $script:passed passed"
}
finally {
    foreach ($identity in $operatorEnvironment.Keys) { [Environment]::SetEnvironmentVariable($identity, $operatorEnvironment[$identity], 'Process') }
    $resolved = [IO.Path]::GetFullPath($root)
    if (-not $resolved.StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath()), [StringComparison]::OrdinalIgnoreCase)) { throw 'Fixture cleanup escaped temp root' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
