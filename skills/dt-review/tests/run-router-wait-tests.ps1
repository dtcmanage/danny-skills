[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$script:AssertionCount = 0
function Assert-True([bool]$Condition, [string]$Message) {
    $script:AssertionCount++
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}
function Write-Utf8([string]$Path, [string]$Content) {
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $Path))
    [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
}
function Get-ProjectSnapshot([string]$Path) {
    return (@(Get-ChildItem -LiteralPath $Path -Recurse -File | Sort-Object FullName | ForEach-Object {
        [IO.Path]::GetRelativePath($Path, $_.FullName) + ':' + (Get-FileHash -LiteralPath $_.FullName).Hash
    }) -join "`n")
}
function Invoke-Fixture([string]$Project, [string]$Tier, [int]$Round, [bool]$Preflight, [string]$Vendor) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = (Get-Command pwsh -ErrorAction Stop).Source
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($arg in @('-NoProfile', '-File', $runner, '-Invoker', $invoker, '-Project', $Project,
        '-Tier', $Tier, '-Round', [string]$Round, '-Vendor', $Vendor)) { [void]$info.ArgumentList.Add($arg) }
    if ($Preflight) { [void]$info.ArgumentList.Add('-Preflight') }
    # No inherited build identity or account inputs are needed by these isolated peers.
    foreach ($name in @('DT_JOB_ID','DT_JOB_DIR','DT_BUILD_COORDINATOR_ID')) { [void]$info.Environment.Remove($name) }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    try {
        [void]$process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        return [pscustomobject]@{ exit_code=$process.ExitCode; stdout=$stdout.Result; stderr=$stderr.Result }
    } finally { $process.Dispose() }
}

$skill = Split-Path -Parent $PSScriptRoot
$repo = Split-Path -Parent (Split-Path -Parent $skill)
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('dt-review-router-wait-' + [guid]::NewGuid().ToString('N'))
$fixture = Join-Path $testRoot 'repo'
$fixtureSkill = Join-Path $fixture 'skills/dt-review'
$invoker = Join-Path $fixtureSkill 'scripts/invoke-claude-round.ps1'
$runner = Join-Path $testRoot 'run-invoker.ps1'
$vendor = Join-Path $testRoot 'fake-claude.ps1'
try {
    Write-Utf8 $invoker (Get-Content -LiteralPath (Join-Path $skill 'scripts/invoke-claude-round.ps1') -Raw)
    Write-Utf8 (Join-Path $fixtureSkill 'scripts/round-effort.ps1') (Get-Content -LiteralPath (Join-Path $skill 'scripts/round-effort.ps1') -Raw)
    Write-Utf8 $runner @'
param([string]$Invoker, [string]$Project, [string]$Tier, [int]$Round, [string]$Vendor, [switch]$Preflight)
try {
    & $Invoker -ProjectPath $Project -Tier $Tier -Round $Round -ClaudeCliPath $Vendor -Preflight:$Preflight -PromptPath (Join-Path $Project 'design/_review/prompts/codex-critique-prompt-v1.md')
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
'@
    Write-Utf8 (Join-Path $fixture 'scripts/model-router/resolve-model.ps1') @'
function Resolve-RouterModel {
    param($Category, $Lane, [switch]$Protected, $Difficulty, $DifficultyReason)
    @{ category=$Category; lane=$Lane; protected=[bool]$Protected; difficulty=$Difficulty; difficulty_reason=$DifficultyReason } |
        ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'request.json')
    Get-Content -LiteralPath (Join-Path $PSScriptRoot 'pick.json') -Raw | ConvertFrom-Json
}
'@
    Write-Utf8 $vendor @'
if ($args -contains '--version') { 'fixture-claude'; exit 0 }
$promptText = [Console]::In.ReadToEnd()
@{ arguments=@($args); prompt=$promptText } | ConvertTo-Json -Depth 4 -Compress |
    Set-Content -LiteralPath (Join-Path $PSScriptRoot 'vendor-call.json')
$result = if ($promptText -match 'single word OK') { 'OK' } else {
    @{ headline='Fixture only'; dimension_assessments=@{ intent='ok'; completeness='ok'; coherence='ok'; resilience='ok'; economy='ok'; feasibility='ok' };
       prior_finding_checks=@(); findings=@(); engagement_with_prior_reasoning='First round.';
       verdict='NOTHING_TO_ADD'; confidence='high'; confidence_reason='Fixture only.' } | ConvertTo-Json -Depth 6 -Compress
}
@{ result=$result; is_error=$false; modelUsage=@{ 'claude-opus-5-5'=@{ inputTokens=1; outputTokens=1 } } } | ConvertTo-Json -Depth 6 -Compress
'@
    $pickPath = Join-Path $fixture 'scripts/model-router/pick.json'
    $requestPath = Join-Path $fixture 'scripts/model-router/request.json'
    $callPath = Join-Path $testRoot 'vendor-call.json'
    foreach ($deadlineMode in @('present','null','absent')) {
        $pick = [ordered]@{ status='wait'; reason='Wait: claude-opus-5-5 drifting on constrained lane claude.'; model=$null; effort=$null; agent_alias=$null }
        if ($deadlineMode -ne 'absent') {
            $pick.resume_after_utc = if ($deadlineMode -eq 'present') { '2026-12-14T05:00:00Z' } else { $null }
            $pick.resume_after_et = if ($deadlineMode -eq 'present') { '2026-12-14 00:00:00 ET' } else { $null }
            $pick.resume_after_source = if ($deadlineMode -eq 'present') { 'fixture-quota-reset' } else { $null }
        }
        Write-Utf8 $pickPath ($pick | ConvertTo-Json -Compress)
        foreach ($tier in @('light','complex')) {
            foreach ($preflight in @($true,$false)) {
                $project = Join-Path $testRoot "wait-$deadlineMode-$tier-$preflight"
                Write-Utf8 (Join-Path $project 'design/_review/draft-v1.md') "# Retained draft`n"
                Write-Utf8 (Join-Path $project 'design/_review/verdicts.json') '[]'
                Write-Utf8 (Join-Path $project 'design/_review/round-authorizations.json') '[]'
                Write-Utf8 (Join-Path $project 'design/_review/prompt-v1.md') 'retained prompt'
                $before = Get-ProjectSnapshot $project
                # Downstream dependencies are deliberately absent in WAIT fixtures:
                # success requires stopping before CLI resolution or state helpers load.
                $result = Invoke-Fixture $project $tier 1 $preflight $vendor
                Assert-True ($result.exit_code -ne 0) 'WAIT did not exit nonzero'
                Assert-True ($result.stderr.StartsWith('Claude review router wait: ')) "WAIT was masked: $($result.stderr)"
                $details = $result.stderr.Substring('Claude review router wait: '.Length) | ConvertFrom-Json -DateKind String
                Assert-True ($details.status -eq 'wait' -and $details.reason -ceq $pick.reason) 'WAIT lost status or original reason'
                foreach ($name in @('resume_after_utc','resume_after_et','resume_after_source')) {
                    $expected = if ($pick.Contains($name)) { $pick[$name] } else { $null }
                    Assert-True ($details.$name -ceq $expected) "WAIT lost $name ($deadlineMode)"
                }
                Assert-True ($result.stderr -notmatch 'RouterEffort|CLI override not found') 'WAIT consumed selection or resolved CLI'
                Assert-True (-not (Test-Path -LiteralPath $callPath)) 'WAIT invoked the vendor'
                Assert-True ((Get-ProjectSnapshot $project) -ceq $before) 'WAIT changed numbered review state'
            }
        }
    }

    # Normal picks run the copied production prompt/receipt/semantic pipeline and
    # parser. Only the router, auth/session boundary and vendor are local peers.
    Copy-Item -LiteralPath (Join-Path $skill 'scripts'), (Join-Path $skill 'references') -Destination $fixtureSkill -Recurse -Force
    Write-Utf8 (Join-Path $fixture 'references/canonical-dimension-contract.md') (Get-Content -LiteralPath (Join-Path $repo 'references/canonical-dimension-contract.md') -Raw)
    foreach ($name in @('claude-cli-result.ps1','wrap-prompt-envelope.ps1')) {
        Copy-Item -LiteralPath (Join-Path $repo "scripts/$name") -Destination (Join-Path $fixture "scripts/$name")
    }
    [void][IO.Directory]::CreateDirectory((Join-Path $fixture 'scripts/security'))
    Copy-Item -LiteralPath (Join-Path $repo 'scripts/security/redact-secrets.ps1') -Destination (Join-Path $fixture 'scripts/security/redact-secrets.ps1')
    Write-Utf8 (Join-Path $fixture 'scripts/claude-headless-auth.ps1') 'function Set-ClaudeHeadlessAuth { param($StartInfo) }'
    Write-Utf8 (Join-Path $fixture 'scripts/worker-session.ps1') @'
function Set-WorkerSessionEnvironment { param($StartInfo) }
function Get-WorkerSessionRule { 'Fixture session rule.' }
'@
    foreach ($alias in @('opus',$null)) {
        Write-Utf8 $pickPath (@{ status='ok'; agent_alias=$alias; model='claude-opus-5-5'; effort='high'; reason='Fixture normal selection'; roster_source='fixture' } | ConvertTo-Json -Compress)
        foreach ($tier in @('light','complex')) {
            foreach ($case in @(@{ round=1; preflight=$true },@{ round=3; preflight=$true },@{ round=1; preflight=$false })) {
                $project = Join-Path $testRoot ([guid]::NewGuid().ToString('N'))
                Write-Utf8 (Join-Path $project 'design/_review/draft-v1.md') "# Fixture design`n`n## Implementation Sequence`n1. Verify fixture scripts with the local test runner.`n"
                Write-Utf8 (Join-Path $project 'design/_review/prompts/codex-critique-prompt-v1.md') 'stale prompt refreshed by receipt'
                $result = Invoke-Fixture $project $tier $case.round $case.preflight $vendor
                Assert-True ($result.exit_code -eq 0) "normal selection failed: $($result.stderr)"
                $output = $result.stdout | ConvertFrom-Json
                $request = Get-Content -LiteralPath $requestPath -Raw | ConvertFrom-Json
                Assert-True ($request.category -eq 'planning' -and $request.lane -eq 'claude' -and $request.difficulty -eq 'hard' -and $request.difficulty_reason) 'normal selection lost fixed hard Claude planning lane'
                Assert-True ($request.protected -eq ($tier -eq 'complex')) 'normal selection lost tier protection'
                $call = Get-Content -LiteralPath $callPath -Raw | ConvertFrom-Json
                $expectedModel = if ($alias) { $alias } else { 'claude-opus-5-5' }
                $expectedEffort = if ($case.round -eq 3) { 'medium' } else { 'high' }
                Assert-True ($call.arguments[[array]::IndexOf($call.arguments, '--model') + 1] -ceq $expectedModel) 'fake vendor received wrong model/alias'
                Assert-True ($call.arguments[[array]::IndexOf($call.arguments, '--effort') + 1] -ceq $expectedEffort) 'fake vendor received wrong round effort'
                Assert-True ($output.status -eq 'ok' -and $output.lane -eq 'claude' -and $output.model -ceq $expectedModel -and $output.resolved_model -eq 'claude-opus-5-5') 'normal selection lost actual vendor provenance'
                if (-not $case.preflight) {
                    $metadata = Get-Content -LiteralPath $output.metadata_path -Raw | ConvertFrom-Json
                    Assert-True ($metadata.router_effort -eq 'high' -and $metadata.reasoning_effort -eq $expectedEffort) 'numbered round lost effort metadata'
                    Assert-True (Test-Path -LiteralPath $output.structured_review_path) 'numbered round did not persist fake review'
                }
                Remove-Item -LiteralPath $callPath -Force
            }
        }
    }
    [pscustomobject]@{ status='ok'; suite='router-wait'; assertions=$script:AssertionCount; wait_cases=12; normal_cases=12 } | ConvertTo-Json -Compress
} finally {
    if (Test-Path -LiteralPath $testRoot) { Remove-Item -LiteralPath $testRoot -Recurse -Force }
}
