param(
    [Parameter(Mandatory)][string]$RunFolder,
    [string]$RolloverName = 'approval-decisions-2740',
    [switch]$PreviewOnly
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$scripts = Join-Path $repo 'skills/dt-build/scripts'
$roll = Join-Path $scripts 'roll-authority-forward.ps1'
$directory = Join-Path $RunFolder "authority-rollover/$RolloverName"
$recovery = @{ RunFolder = $RunFolder; BuildStatePath = (Join-Path $RunFolder '_build-state.md'); RolloverDirectory = $directory }
function Assert-Success([string]$Step) { if ($LASTEXITCODE -ne 0) { throw "$Step failed; do not install or resume." } }
& pwsh -NoProfile -File $roll -Action prepare -ClosedApprovals -IncludeConsumedOpenMilestone -CarryAll @recovery
Assert-Success 'Prepare'
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'decisions.json') -Destination (Join-Path $directory 'decisions.json')
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'consolidations.json') -Destination (Join-Path $directory 'consolidations.json')
& pwsh -NoProfile -File $roll -Action decide @recovery
Assert-Success 'Decide'
& pwsh -NoProfile -File $roll -Action compose @recovery
Assert-Success 'Compose'
# preview contains "review": its stdout MUST remain outside the rollover folder.
$previewPath = Join-Path $RunFolder "$RolloverName-preview.json"
& pwsh -NoProfile -File $roll -Action preview @recovery | Set-Content -LiteralPath $previewPath
Assert-Success 'Preview'
Get-Content -Raw $previewPath | ConvertFrom-Json | Select-Object bootstrap_chars,ceiling_chars,archived_approvals,review_required,installable | ConvertTo-Json -Compress
if ($PreviewOnly) { exit 0 }
& pwsh -NoProfile -File (Join-Path $scripts 'invoke-codex-chunk.ps1') -ProjectPath $repo -Category code-review -Protected -SelectionReason 'Independent stale/covers review of stacked approval decisions, consumed M01-M05 allowances, continuing product restrictions and every open-M06 hold; no earlier reviews.' -ReadOnly -AdHoc -SingleDispatch -Effort high -PromptPath (Join-Path $directory 'review-prompt.md') -OutputPath (Join-Path $directory 'review.json') -Json
Assert-Success 'Independent review'
& pwsh -NoProfile -File $roll -Action verify @recovery
Assert-Success 'Verify'
& pwsh -NoProfile -File $roll -Action install -CandidateOnly @recovery | Set-Content -LiteralPath (Join-Path $RunFolder "$RolloverName-reviewed-preview.json")
Assert-Success 'Reviewed candidate'
& pwsh -NoProfile -File $roll -Action install @recovery | Set-Content -LiteralPath (Join-Path $RunFolder "$RolloverName-install-result.json")
Assert-Success 'Install'
& pwsh -NoProfile -File (Join-Path $scripts 'verify-authority-digest.ps1') -RunFolder $RunFolder -BuildStatePath $recovery.BuildStatePath -PreferDigest
Assert-Success 'Digest verification'
